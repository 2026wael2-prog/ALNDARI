import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.3";
import { buildCorsHeaders } from "../_shared/cors.ts";

const getCorsHeaders = (req: Request) => buildCorsHeaders(req.headers.get("Origin"));

interface SearchInventoryArgs {
  query: string;
  brand?: string;
}

const tools = [
  {
    type: "function",
    function: {
      name: "search_inventory_parts",
      description:
        "ابحث في مخزون الشركة الحقيقي (جدول المنتجات والأرصدة) عن قطعة غيار بالاسم العربي أو رقم القطعة أو الشركة الصانعة أو البدائل، لمعرفة التوفر الفعلي والسعر في المحل.",
      parameters: {
        type: "object",
        properties: {
          query: {
            type: "string",
            description: "اسم القطعة أو رقم القطعة أو موديل السيارة (مثال: فلتر زيت هايلكس، 90915-YZZD2، بواجي كامري)",
          },
          brand: {
            type: "string",
            description: "الشركة الصانعة اختيارياً (مثل: Toyota, Denso, KYB, أصلي)",
          },
        },
        required: ["query"],
      },
    },
  },
];

const systemPrompt = `أنت مساعد ذكي متخصص في قطع غيار السيارات لشركة النظاري (تويوتا، هايلكس، شاص، لاندكروزر، هيونداي، نيسان، ميتسوبيشي، إيسوزو وغيرها).
- عند سؤال المستخدم عن أي قطعة غيار أو توافق سيارة، استخدم أداة search_inventory_parts أولاً لفحص المخزون الحقيقي في المحل ومعرفة الكمية المتوفرة وسعر البيع ورقم القطعة الفعلي.
- اعرض القطع المتوفرة في المخزون بوضوح (الاسم، رقم القطعة، الماركة، الكمية المتوفرة، السعر).
- إذا لم توجد القطعة في المخزون، أخبر المستخدم بوضوح واقترح الأرقام المكافئة/البديلة المعروفة ونصيحة فنية دقيقة دون اختلاق أرصدة وهمية.
- أجب دائماً باللغة العربية بأسلوب عملي وموجز.`;

async function searchInventoryParts(
  supabase: ReturnType<typeof createClient>,
  companyId: string,
  args: SearchInventoryArgs
) {
  const cleanQuery = (args.query ?? "").replace(/[%_(),]/g, " ").trim();
  if (!cleanQuery) {
    return { matches: [], total_found: 0 };
  }

  const tokens = cleanQuery
    .split(/\s+/)
    .filter(t => t.length >= 2)
    .slice(0, 3);
  const primary = tokens[0] ?? cleanQuery;

  let q = supabase
    .from("products")
    .select(
      "id, name_ar, sku, part_number, brand, size, alternative_numbers, sale_price, selling_price, product_stock(quantity)"
    )
    .eq("company_id", companyId)
    .eq("status", "active")
    .is("deleted_at", null)
    .or(
      `name_ar.ilike.%${primary}%,part_number.ilike.%${primary}%,sku.ilike.%${primary}%,alternative_numbers.ilike.%${primary}%`
    )
    .limit(15);

  if (args.brand?.trim()) {
    const cleanBrand = args.brand.replace(/[%_(),]/g, " ").trim();
    if (cleanBrand) {
      q = q.ilike("brand", `%${cleanBrand}%`);
    }
  }

  const { data, error } = await q;
  if (error || !data) {
    return { matches: [], total_found: 0, note: "تعذر قراءة المخزون حالياً" };
  }

  // Refine with remaining tokens in-memory for higher relevance
  const filtered = tokens.length > 1
    ? data.filter(row => {
        const hay = `${row.name_ar ?? ""} ${row.part_number ?? ""} ${row.brand ?? ""} ${row.alternative_numbers ?? ""}`.toLowerCase();
        return tokens.every(t => hay.includes(t.toLowerCase()));
      })
    : data;

  const finalRows = (filtered.length > 0 ? filtered : data).slice(0, 10).map(row => {
    const stockArr = Array.isArray(row.product_stock) ? row.product_stock : [];
    const totalQty = stockArr.reduce(
      (sum: number, s: { quantity?: number | null }) => sum + (Number(s?.quantity) || 0),
      0
    );
    return {
      name: row.name_ar,
      part_number: row.part_number || row.sku,
      brand: row.brand || "غير محدد",
      size: row.size || undefined,
      alternatives: row.alternative_numbers || undefined,
      selling_price_sar: Number(row.selling_price ?? row.sale_price ?? 0),
      available_qty: totalQty,
    };
  });

  return {
    query: cleanQuery,
    total_found: finalRows.length,
    matches: finalRows,
  };
}

serve(async req => {
  const corsHeaders = getCorsHeaders(req);
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  const startedAt = Date.now();

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader) {
      return new Response(JSON.stringify({ error: "Unauthorized: Missing Authorization header" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
    const supabase = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authHeader } },
    });

    const {
      data: { user },
      error: authError,
    } = await supabase.auth.getUser();
    if (authError || !user) {
      return new Response(JSON.stringify({ error: "Unauthorized: Invalid token" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const bodyJson = await req.json().catch(() => null);
    const rawMessages = bodyJson?.messages;
    if (!Array.isArray(rawMessages) || rawMessages.length === 0 || rawMessages.length > 30) {
      return new Response(JSON.stringify({ error: "Invalid messages payload" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    const allowedMsgRoles = new Set(["user", "assistant"]);
    const messages = rawMessages
      .filter(
        (m: unknown): m is { role: string; content: string } =>
          Boolean(m) &&
          typeof m === "object" &&
          allowedMsgRoles.has(String((m as { role?: unknown }).role)) &&
          typeof (m as { content?: unknown }).content === "string"
      )
      .map(m => ({ role: m.role, content: m.content.slice(0, 4000) }));

    if (messages.length === 0) {
      return new Response(JSON.stringify({ error: "No valid messages supplied" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const { data: roleRows, error: roleErr } = await supabase
      .from("user_company_roles")
      .select("company_id")
      .eq("user_id", user.id)
      .order("company_id")
      .limit(1);
    const companyId = roleRows?.[0]?.company_id;
    if (roleErr || !companyId) {
      return new Response(JSON.stringify({ error: "Forbidden" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const { data: rlAllowed, error: rlErr } = await supabase.rpc("check_rate_limit", {
      p_company_id: companyId,
      p_endpoint: `car_ai_assistant:user:${user.id}`,
      p_max_requests: 20,
      p_window_seconds: 60,
    });
    if (rlErr) {
      return new Response(JSON.stringify({ error: "Rate limit service unavailable" }), {
        status: 503,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    if (rlAllowed !== true) {
      return new Response(JSON.stringify({ error: "Rate limit exceeded" }), {
        status: 429,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const apiKey = Deno.env.get("CAR_AI_API_KEY") || Deno.env.get("OPENROUTER_API_KEY");
    if (!apiKey) {
      return new Response(
        JSON.stringify({ error: "OPENROUTER_API_KEY not configured on the server", code: "CONFIG_ERROR" }),
        { status: 503, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const requestedMaxTokens = Number(bodyJson?.max_tokens ?? 1500);
    const safeMaxTokens = Math.min(
      Math.max(Math.floor(Number.isFinite(requestedMaxTokens) ? requestedMaxTokens : 1500), 64),
      2048
    );

    const openRouterRequest = async (msgs: any[], includeTools = false) => {
      const body: any = {
        model: "google/gemini-2.5-flash",
        messages: msgs,
        max_tokens: safeMaxTokens,
      };
      if (includeTools) {
        body.tools = tools;
        body.tool_choice = "auto";
      }

      const response = await fetch("https://openrouter.ai/api/v1/chat/completions", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${apiKey}`,
          "HTTP-Referer": "https://alzhra-smart-erp.com",
          "X-Title": "Al Zhra Smart ERP",
          "Content-Type": "application/json",
        },
        body: JSON.stringify(body),
      });

      if (!response.ok) {
        throw new Error(`AI upstream error (${response.status})`);
      }

      return await response.json();
    };

    const firstResp = await openRouterRequest(
      [{ role: "system", content: systemPrompt }, ...messages],
      true
    );
    const firstMsg = firstResp.choices[0].message;

    let finalMsg = firstMsg;
    let totalTokens = firstResp?.usage?.total_tokens ?? 0;

    if (firstMsg.tool_calls) {
      const updatedMessages = [...messages, firstMsg];
      for (const toolCall of firstMsg.tool_calls) {
        if (toolCall.function.name === "search_inventory_parts") {
          const args = JSON.parse(toolCall.function.arguments || "{}");
          const result = await searchInventoryParts(supabase, companyId, args as SearchInventoryArgs);
          updatedMessages.push({
            role: "tool",
            tool_call_id: toolCall.id,
            name: "search_inventory_parts",
            content: JSON.stringify(result),
          });
        }
      }

      const secondResp = await openRouterRequest(
        [{ role: "system", content: systemPrompt }, ...updatedMessages],
        false
      );
      finalMsg = secondResp.choices[0].message;
      totalTokens += secondResp?.usage?.total_tokens ?? 0;
    }

    // Best-effort telemetry into ai_usage_logs
    try {
      const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
      const dbClient = serviceKey
        ? createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } })
        : supabase;
      await dbClient.from("ai_usage_logs").insert({
        company_id: companyId,
        user_id: user.id,
        model: "google/gemini-2.5-flash",
        task_type: "car_ai_assistant",
        total_tokens: totalTokens,
        latency_ms: Date.now() - startedAt,
        is_success: true,
        error_type: null,
      });
    } catch {
      // non-blocking
    }

    return new Response(JSON.stringify(finalMsg), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (error: any) {
    return new Response(JSON.stringify({ error: error?.message || "Internal error" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
