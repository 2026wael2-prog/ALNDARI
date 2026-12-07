import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { createClient } from 'jsr:@supabase/supabase-js@2';

/**
 * telegram-intelligence-webhook
 * Handles authorized Telegram Bot commands (/summary, /buy, /part <query>)
 * and inline approval callbacks (approve:<recId>, postpone:<recId>).
 * Security: Validates Telegram secret header AND matches chat_id against
 * `messaging_config` with `telegram_enabled = true`, enforces approver allowlist,
 * and transitions recommendations via `fn_transition_intelligence_decision` for full audit trail.
 */

const corsHeaders: Record<string, string> = {
  'Content-Type': 'application/json',
};

function escapeHtml(value: unknown): string {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

async function safeEqual(a: string, b: string): Promise<boolean> {
  if (!a || !b) return false;
  const enc = new TextEncoder();
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest('SHA-256', enc.encode(a)),
    crypto.subtle.digest('SHA-256', enc.encode(b)),
  ]);
  const va = new Uint8Array(ha);
  const vb = new Uint8Array(hb);
  let diff = 0;
  for (let i = 0; i < va.length; i += 1) {
    diff |= va[i]! ^ vb[i]!;
  }
  return diff === 0;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function isAuthorizedApprover(allowlistRaw: string, companyId: string, senderTelegramId: string): boolean {
  if (!senderTelegramId) return false;
  const entries = allowlistRaw.split(',').map((s) => s.trim()).filter(Boolean);
  if (entries.length === 0) return false;
  for (const entry of entries) {
    if (entry.includes(':')) {
      const [cid, uid] = entry.split(':').map((s) => s.trim());
      if (cid === companyId && uid === senderTelegramId) return true;
    } else if (entry === senderTelegramId) {
      return true;
    }
  }
  return false;
}

async function replyTelegram(botToken: string, chatId: string, text: string): Promise<void> {
  const res = await fetch(`https://api.telegram.org/bot${botToken}/sendMessage`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ chat_id: chatId, text, parse_mode: 'HTML' }),
  });
  if (!res.ok) {
    console.error('[telegram-intelligence-webhook] sendMessage failed:', res.status);
  }
}

async function answerCallback(botToken: string, callbackQueryId: string, text?: string): Promise<void> {
  if (!callbackQueryId) return;
  await fetch(`https://api.telegram.org/bot${botToken}/answerCallbackQuery`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ callback_query_id: callbackQueryId, ...(text ? { text } : {}) }),
  }).catch(() => {});
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response(null, { status: 204, headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), { status: 405, headers: corsHeaders });
  }

  try {
    const expectedSecret = Deno.env.get('TELEGRAM_WEBHOOK_SECRET')?.trim();
    if (!expectedSecret) {
      return new Response(
        JSON.stringify({ error: 'Webhook secret is not configured' }),
        { status: 503, headers: corsHeaders }
      );
    }
    const incomingSecret = req.headers.get('x-telegram-bot-api-secret-token') ?? '';
    if (!(await safeEqual(incomingSecret, expectedSecret))) {
      return new Response(JSON.stringify({ error: 'Unauthorized webhook secret' }), { status: 401, headers: corsHeaders });
    }

    const update = await req.json();
    const message = update?.message;
    const callback = update?.callback_query;
    const rawChatId = String(message?.chat?.id ?? callback?.message?.chat?.id ?? '');
    if (!rawChatId) {
      return new Response(JSON.stringify({ ok: true, ignored: true }), { status: 200, headers: corsHeaders });
    }

    const supabase = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
    );

    const { data: cfg, error: cfgErr } = await supabase
      .from('messaging_config')
      .select('company_id, telegram_bot_token, telegram_chat_id, telegram_enabled')
      .eq('telegram_chat_id', rawChatId)
      .eq('telegram_enabled', true)
      .limit(1)
      .maybeSingle();

    if (cfgErr) {
      return new Response(JSON.stringify({ error: `Config lookup failed: ${cfgErr.message}` }), { status: 500, headers: corsHeaders });
    }
    if (!cfg || !cfg.telegram_bot_token) {
      return new Response(JSON.stringify({ error: 'Unauthorized chat_id' }), { status: 403, headers: corsHeaders });
    }

    const companyId = cfg.company_id as string;
    const botToken = cfg.telegram_bot_token as string;

    // 1) Handle inline approval callbacks (fail-closed + audited state transition)
    if (callback?.data) {
      const approverIdsRaw = Deno.env.get('TELEGRAM_AUTHORIZED_APPROVER_IDS')?.trim() ?? '';
      const senderTelegramId = String(callback?.from?.id ?? '');
      if (!isAuthorizedApprover(approverIdsRaw, companyId, senderTelegramId)) {
        await answerCallback(botToken, String(callback.id ?? ''), 'غير مصرح لك بالاعتماد');
        return new Response(JSON.stringify({ error: 'Forbidden approver' }), { status: 403, headers: corsHeaders });
      }

      const [action, recId] = String(callback.data).split(':');
      if ((action === 'approve' || action === 'postpone') && recId && UUID_RE.test(recId)) {
        const toState = action === 'approve' ? 'approved' : 'postponed';
        const { error: trErr } = await supabase.rpc('fn_transition_intelligence_decision', {
          p_company_id: companyId,
          p_recommendation_id: recId,
          p_to_state: toState,
          p_reason: action === 'approve' ? 'اعتماد عبر تيليجرام' : 'تأجيل عبر تيليجرام',
          p_metadata: { source: 'telegram_webhook', telegram_user_id: senderTelegramId, chat_id: rawChatId },
        });

        const safeRecId = escapeHtml(recId);
        if (trErr) {
          await answerCallback(botToken, String(callback.id ?? ''), 'تعذر تحديث التوصية');
          await replyTelegram(botToken, rawChatId, `⚠️ تعذر تحديث التوصية <code>${safeRecId}</code>: ${escapeHtml(trErr.message)}`);
        } else {
          await answerCallback(botToken, String(callback.id ?? ''), action === 'approve' ? 'تم الاعتماد' : 'تم التأجيل');
          await replyTelegram(
            botToken,
            rawChatId,
            action === 'approve'
              ? `✅ تم اعتماد التوصية رقم <code>${safeRecId}</code> بنجاح وتسجيلها في سجل التدقيق.`
              : `⏸️ تم تأجيل التوصية رقم <code>${safeRecId}</code>.`
          );
        }
      } else {
        await answerCallback(botToken, String(callback.id ?? ''), 'أمر غير صالح');
      }
      return new Response(JSON.stringify({ ok: true }), { status: 200, headers: corsHeaders });
    }

    // 2) Handle text commands
    const text = String(message?.text ?? '').trim();
    if (text.startsWith('/summary')) {
      const { count: pendingCount, error: cntErr } = await supabase
        .from('inv_intelligence_recommendations')
        .select('id', { count: 'exact', head: true })
        .eq('company_id', companyId)
        .eq('status', 'pending');

      if (cntErr) {
        await replyTelegram(botToken, rawChatId, '⚠️ تعذر جلب ملخص ذكاء المخزون حالياً.');
      } else {
        await replyTelegram(
          botToken,
          rawChatId,
          `📊 <b>ملخص ذكاء المخزون</b>\n• التوصيات المعلقة بانتظار القرار: <b>${pendingCount ?? 0}</b>\nاستخدم <code>/buy</code> لأهم توصيات الشراء أو <code>/part اسم_الصنف</code> للبحث السريع.`
        );
      }
    } else if (text.startsWith('/buy')) {
      const { data: recs, error: buyErr } = await supabase
        .from('inv_intelligence_recommendations')
        .select('id, recommended_qty, urgency, products(name_ar)')
        .eq('company_id', companyId)
        .eq('rec_type', 'purchase')
        .eq('status', 'pending')
        .order('created_at', { ascending: false })
        .limit(8);

      if (buyErr) {
        await replyTelegram(botToken, rawChatId, '⚠️ تعذر جلب توصيات الشراء حالياً.');
      } else {
        const lines = (recs ?? []).map((r, i) => {
          const prodRel = r.products as { name_ar?: string } | { name_ar?: string }[] | null;
          const prodName = Array.isArray(prodRel) ? prodRel[0]?.name_ar : prodRel?.name_ar;
          return `${i + 1}. <b>${escapeHtml(prodName ?? 'صنف')}</b> — الكمية: <b>${escapeHtml(r.recommended_qty)}</b> (${escapeHtml(r.urgency)})`;
        });
        await replyTelegram(
          botToken,
          rawChatId,
          lines.length > 0
            ? `🛒 <b>أهم توصيات الشراء المعلقة:</b>\n${lines.join('\n')}`
            : '✅ لا توجد توصيات شراء معلقة حالياً.'
        );
      }
    } else if (text.startsWith('/part')) {
      const rawQuery = text.replace(/^\/part\s*/i, '').trim().slice(0, 64);
      const sanitized = rawQuery.replace(/["\\%_(),*]/g, '').trim();
      if (!sanitized || sanitized.length < 2) {
        await replyTelegram(botToken, rawChatId, 'يرجى كتابة اسم الصنف أو رقمه بعد الأمر (حرفين على الأقل)، مثال: <code>/part 1200</code>');
      } else {
        const safeQuery = `"%${sanitized}%"`;
        const { data: prods, error: partErr } = await supabase
          .from('products')
          .select('id, name_ar, sku, part_number, brand')
          .eq('company_id', companyId)
          .is('deleted_at', null)
          .or(`name_ar.ilike.${safeQuery},sku.ilike.${safeQuery},part_number.ilike.${safeQuery}`)
          .limit(5);

        const safeDisplayQuery = escapeHtml(sanitized);
        if (partErr) {
          await replyTelegram(botToken, rawChatId, `⚠️ تعذر البحث عن "${safeDisplayQuery}" حالياً.`);
        } else {
          const lines = (prods ?? []).map(
            (p, i) => `${i + 1}. <b>${escapeHtml(p.name_ar)}</b> | SKU: <code>${escapeHtml(p.sku ?? '—')}</code> | P/N: <code>${escapeHtml(p.part_number ?? '—')}</code>`
          );
          await replyTelegram(
            botToken,
            rawChatId,
            lines.length > 0 ? `🔍 <b>نتائج البحث عن "${safeDisplayQuery}":</b>\n${lines.join('\n')}` : `لم يتم العثور على أصناف مطابقة لـ "${safeDisplayQuery}".`
          );
        }
      }
    }

    return new Response(JSON.stringify({ ok: true }), { status: 200, headers: corsHeaders });
  } catch (e) {
    return new Response(JSON.stringify({ error: (e as Error).message }), { status: 500, headers: corsHeaders });
  }
});
