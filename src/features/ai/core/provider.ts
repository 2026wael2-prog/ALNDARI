import { logger } from '../../../core/utils/logger';
/**
 * AI Module - Provider (OpenRouter API client)
 * Handles communication with the AI model API.
 */
import { STRICT_SYSTEM_ROLE } from './prompts';
import { getActiveModel, getModelProvider } from './config';
import { supabase, AI_FEATURES_ENABLED } from '../../../lib/supabaseClient';
import { aiMetrics } from './metrics';

export type AIMessageContentPart =
  | { type: 'text'; text: string }
  | { type: 'image_url'; image_url: { url: string; detail?: 'low' | 'high' | 'auto' } };

export interface AIMultimodalMessage {
  role: 'system' | 'user' | 'assistant';
  content: string | AIMessageContentPart[];
}

export const SMART_IMPORT_FAST_MODEL = 'deepseek-chat';
export const SMART_IMPORT_PRO_MODEL = 'deepseek-reasoner';
export const VISION_FAST_MODEL = SMART_IMPORT_FAST_MODEL;
export const VISION_PRO_MODEL = SMART_IMPORT_PRO_MODEL;

// ── AI Response Types ─────────────────────────────────
interface AIResponseChoice {
  message: {
    content: string;
    role?: string;
  };
  finish_reason?: string;
  index?: number;
}

interface AIResponse {
  choices: AIResponseChoice[];
  usage?: {
    prompt_tokens: number;
    completion_tokens: number;
    total_tokens: number;
  };
  model?: string;
}

interface AIMetricData {
  model: string;
  taskType: string;
  latencyMs: number;
  success: boolean;
  tokensUsed?: {
    prompt: number;
    completion: number;
    total: number;
  };
  errorType?: string;
}
// ──────────────────────────────────────────────────────

let cachedPlatformAIFlag = true;
let lastPlatformAICheck = 0;

export function invalidatePlatformAICache(): void {
  lastPlatformAICheck = 0;
}

// Check if AI features are enabled (compile constant + dynamic Super Admin feature flag)
async function checkAIEnabled(): Promise<void> {
  if (!AI_FEATURES_ENABLED) {
    throw new Error('ميزات الذكاء الاصطناعي معطلة حالياً في النظام.');
  }

  const now = Date.now();
  if (now - lastPlatformAICheck > 30_000) {
    try {
      const { data } = await supabase
        .from('system_platform_configs')
        .select('value')
        .eq('key', 'feature_flags')
        .maybeSingle();

      if (
        data !== null &&
        data.value !== null &&
        typeof data.value === 'object' &&
        !Array.isArray(data.value)
      ) {
        const flags = data.value as Record<string, unknown>;
        cachedPlatformAIFlag = flags.ai_assistance !== false;
      } else {
        cachedPlatformAIFlag = true;
      }
    } catch {
      // Fail open if database query fails
      cachedPlatformAIFlag = true;
    }
    lastPlatformAICheck = now;
  }

  if (!cachedPlatformAIFlag) {
    throw new Error('خدمات الذكاء الاصطناعي معطلة حالياً من قبل إدارة المنصة.');
  }
}

export async function generateAIContent(
  prompt: string,
  systemInstruction: string = STRICT_SYSTEM_ROLE,
  options?: { jsonMode?: boolean; temperature?: number; maxTokens?: number; taskType?: string }
): Promise<string> {
  await checkAIEnabled();

  const isJson = options?.jsonMode ?? true;
  const taskType = options?.taskType ?? 'general';
  const model = getActiveModel();
  const provider = getModelProvider(model);

  const finalSystemInstruction = isJson
    ? `${systemInstruction}\n\nيجب أن يكون الرد بصيغة JSON صالحة وحصرية.`
    : systemInstruction;

  const startTime = performance.now();

  try {
    // 1. Ensure user has a valid authenticated session before hitting ai-proxy
    const { data: sessionData } = await supabase.auth.getSession();
    let session = sessionData?.session;

    if (session && session.expires_at && session.expires_at * 1000 - Date.now() < 60_000) {
      try {
        const { data: refreshData } = await supabase.auth.refreshSession();
        if (refreshData?.session) {
          session = refreshData.session;
        }
      } catch {
        /* proceed with existing session */
      }
    }

    if (!session?.access_token) {
      throw new Error('AUTH_MISSING: يرجى تسجيل الدخول لاستخدام ميزات المساعد الذكي.');
    }

    const { data, error } = await supabase.functions.invoke('ai-proxy', {
      headers: {
        Authorization: `Bearer ${session.access_token}`,
      },
      body: {
        prompt,
        model,
        provider,
        systemInstruction: finalSystemInstruction,
        temperature: options?.temperature ?? 0.1,
        maxTokens: options?.maxTokens ?? 1500,
        jsonMode: isJson,
        taskType,
      },
    });

    const latencyMs = performance.now() - startTime;

    if (error) {
      const errorMessage = (error as { message?: string }).message ?? '';
      const errorCode = (error as { code?: string }).code ?? '';

      // Handle specific error codes
      let errorType = 'proxy_error';
      if (errorMessage.includes('402') || errorCode === 'INSUFFICIENT_FUNDS') {
        errorType = 'insufficient_funds';
      } else if (errorMessage.includes('429') || errorCode === 'RATE_LIMIT') {
        errorType = 'rate_limit';
      } else if (errorCode === 'CONFIG_ERROR') {
        errorType = 'config_error';
      } else if (
        errorCode === 'AUTH_MISSING' ||
        errorCode === 'AUTH_INVALID' ||
        errorMessage.includes('401') ||
        errorMessage.toLowerCase().includes('unauthorized')
      ) {
        errorType = 'auth_error';
      }

      aiMetrics.recordMetric({
        model,
        taskType,
        latencyMs,
        success: false,
        errorType,
      });

      logger.error('provider', 'AI Proxy Error:', error);

      // Provide user-friendly error messages
      if (errorType === 'insufficient_funds') {
        throw new Error(
          'رصيد مزوّد الذكاء الاصطناعي (DeepSeek) غير كافٍ لإتمام هذه العملية. يرجى شحن الرصيد.'
        );
      } else if (errorType === 'rate_limit') {
        throw new Error(
          'تم تجاوز الحد المسموح من الطلبات. يرجى الانتظار قليلاً والمحاولة مرة أخرى.'
        );
      } else if (errorType === 'config_error') {
        throw new Error(
          'خطأ في إعدادات الخادم: مفتاح DEEPSEEK_API_KEY غير مُكوّن في Supabase Edge Functions.'
        );
      } else if (errorType === 'auth_error') {
        throw new Error('غير مصرح: يرجى تسجيل الدخول مرة أخرى لاستخدام الذكاء الاصطناعي.');
      }

      throw new Error(`تعذر الاتصال بالمساعد الذكي: ${errorMessage}`);
    }

    // Extract token usage if available from the proxy response
    const aiResponse = data as AIResponse;
    const usage = aiResponse?.usage;

    const metricData: AIMetricData = {
      model,
      taskType,
      latencyMs,
      success: true,
    };

    if (usage) {
      metricData.tokensUsed = {
        prompt: usage.prompt_tokens,
        completion: usage.completion_tokens,
        total: usage.total_tokens,
      };
    }

    aiMetrics.recordMetric(metricData);

    // Edge Function returns the full OpenRouter response
    const content = aiResponse?.choices?.[0]?.message?.content ?? '';

    if (!content) {
      logger.warn('provider', '[AI Provider] Empty response from AI model');
      throw new Error('رد فارغ من المساعد الذكي. يرجى المحاولة مرة أخرى.');
    }

    return content;
  } catch (err) {
    const latencyMs = performance.now() - startTime;

    // Only record if it wasn't already recorded in the error block above
    if (!(err instanceof Error && err.message.includes('تعذر الاتصال'))) {
      aiMetrics.recordMetric({
        model,
        taskType,
        latencyMs,
        success: false,
        errorType:
          err instanceof Error && err.message.includes('معطل') ? 'disabled' : 'network_or_unknown',
      });
    }
    throw err;
  }
}

/**
 * Multimodal AI invocation (images + structured text) routed through `ai-proxy`
 * using OpenRouter vision-capable models (Gemini 2.5 Flash / Gemini 2.5 Pro).
 */
export async function generateMultimodalAIContent(
  messages: AIMultimodalMessage[],
  options?: {
    model?: string;
    jsonMode?: boolean;
    temperature?: number;
    maxTokens?: number;
    taskType?: string;
  }
): Promise<string> {
  await checkAIEnabled();

  const model = options?.model ?? VISION_FAST_MODEL;
  const provider = getModelProvider(model);
  const isJson = options?.jsonMode ?? true;
  const taskType = options?.taskType ?? 'invoice_vision_extract';
  const startTime = performance.now();

  try {
    const { data: sessionData } = await supabase.auth.getSession();
    let session = sessionData?.session;

    if (session && session.expires_at && session.expires_at * 1000 - Date.now() < 60_000) {
      try {
        const { data: refreshData } = await supabase.auth.refreshSession();
        if (refreshData?.session) {
          session = refreshData.session;
        }
      } catch {
        /* proceed with existing session */
      }
    }

    if (!session?.access_token) {
      throw new Error('AUTH_MISSING: يرجى تسجيل الدخول لاستخدام ميزات الاستيراد الذكي.');
    }

    const { data, error } = await supabase.functions.invoke('ai-proxy', {
      headers: {
        Authorization: `Bearer ${session.access_token}`,
      },
      body: {
        messages,
        model,
        provider,
        temperature: options?.temperature ?? 0.05,
        maxTokens: options?.maxTokens ?? 8192,
        jsonMode: isJson,
        taskType,
      },
    });

    const latencyMs = performance.now() - startTime;

    if (error) {
      const errorMessage = (error as { message?: string }).message ?? '';
      const errorCode = (error as { code?: string }).code ?? '';
      let errorType = 'proxy_error';
      if (errorMessage.includes('402') || errorCode === 'INSUFFICIENT_FUNDS') {
        errorType = 'insufficient_funds';
      } else if (errorMessage.includes('429') || errorCode === 'RATE_LIMIT') {
        errorType = 'rate_limit';
      } else if (errorCode === 'CONFIG_ERROR') {
        errorType = 'config_error';
      } else if (
        errorCode === 'AUTH_MISSING' ||
        errorCode === 'AUTH_INVALID' ||
        errorMessage.includes('401') ||
        errorMessage.toLowerCase().includes('unauthorized')
      ) {
        errorType = 'auth_error';
      }

      aiMetrics.recordMetric({ model, taskType, latencyMs, success: false, errorType });
      logger.error('provider', 'Multimodal AI Proxy Error:', error);

      if (errorType === 'insufficient_funds') {
        throw new Error('رصيد DeepSeek غير كافٍ لتحليل الفاتورة. يرجى شحن الرصيد.');
      }
      if (errorType === 'rate_limit') {
        throw new Error('تم تجاوز الحد المسموح من الطلبات. يرجى الانتظار دقيقة والمحاولة مرة أخرى.');
      }
      if (errorType === 'config_error') {
        throw new Error('خطأ في إعدادات الخادم: مفتاح DEEPSEEK_API_KEY غير مُكوّن في Supabase Edge Functions.');
      }
      if (errorType === 'auth_error') {
        throw new Error('غير مصرح: يرجى تسجيل الدخول مرة أخرى لاستخدام الذكاء الاصطناعي.');
      }
      throw new Error(`تعذر تحليل المستند عبر الذكاء الاصطناعي: ${errorMessage}`);
    }

    const aiResponse = data as AIResponse;
    const usage = aiResponse?.usage;
    const metricData: AIMetricData = { model, taskType, latencyMs, success: true };
    if (usage) {
      metricData.tokensUsed = {
        prompt: usage.prompt_tokens,
        completion: usage.completion_tokens,
        total: usage.total_tokens,
      };
    }
    aiMetrics.recordMetric(metricData);

    const content = aiResponse?.choices?.[0]?.message?.content ?? '';
    if (!content) {
      throw new Error('رد فارغ من نموذج الذكاء الاصطناعي. يرجى المحاولة بصورة أوضح أو بنموذج Pro.');
    }
    return content;
  } catch (err) {
    const latencyMs = performance.now() - startTime;
    if (!(err instanceof Error && err.message.includes('تعذر تحليل'))) {
      aiMetrics.recordMetric({
        model,
        taskType,
        latencyMs,
        success: false,
        errorType:
          err instanceof Error && err.message.includes('معطل') ? 'disabled' : 'network_or_unknown',
      });
    }
    throw err;
  }
}
