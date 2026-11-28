import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.3"
import { buildCorsHeaders } from '../_shared/cors.ts'

declare const EdgeRuntime: { waitUntil: (promise: Promise<unknown>) => void } | undefined;

// ============================================================
// Edge Function: vin-parts — REAL parts lookup (no AI)
// Sources of truth (in priority order):
//   1) ai_part_lookup_cache (Supabase DB) — fastest, no network
//   2) megazip.net — free OEM catalog (server-rendered HTML)
// ============================================================

const CACHE_TTL_DAYS = 30;
const RATE_LIMIT = { maxRequests: 30, windowSeconds: 60 };

const USER_AGENTS = [
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4.1 Safari/605.1.15',
  'Mozilla/5.0 (X11; Linux x86_64; rv:125.0) Gecko/20100101 Firefox/125.0',
];

const corsHeaders = (origin: string | null) => buildCorsHeaders(origin);

function jsonResp(data: unknown, status = 200, headers: Record<string, string>) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...headers, 'Content-Type': 'application/json' },
  });
}

function cleanText(s: string): string {
  return s
    .replace(/<[^>]+>/g, '')
    .replace(/&amp;/g, '&')
    .replace(/&nbsp;/g, ' ')
    .replace(/&#39;/g, "'")
    .replace(/\s+/g, ' ')
    .trim();
}

interface MegazipPart {
  partNumber: string;
  name: string;
  make: string | null;
  url: string;
}

function parseMegazipResults(html: string, searched: string): MegazipPart[] {
  const seen = new Set<string>();
  const parts: MegazipPart[] = [];
  const re = /<a[^>]+href="(\/zapchasti-dlya\/([^\/]+)\/([^\/"?#]+))[^"]*"[^>]*>([\s\S]*?)<\/a>/gi;
  let m;
  while ((m = re.exec(html)) !== null) {
    const url = m[1];
    const make = m[2];
    const name = cleanText(m[4]);
    if (!name || name.length < 3) continue;
    const partNumber = m[3] ? decodeURIComponent(m[3]) : searched;
    const key = `${make}|${name}`.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    parts.push({ partNumber, name, make, url });
  }
  return parts;
}

function sleep(ms: number) { return new Promise(r => setTimeout(r, ms)); }

async function fetchMegazip(partNumber: string): Promise<MegazipPart[]> {
  const ua = USER_AGENTS[Math.floor(Math.random() * USER_AGENTS.length)];
  const url = `https://megazip.net/search?q=${encodeURIComponent(partNumber)}`;

  for (let attempt = 1; attempt <= 2; attempt++) {
    const controller = new AbortController();
    const tid = setTimeout(() => controller.abort(), 12_000);
    try {
      const resp = await fetch(url, {
        signal: controller.signal,
        headers: {
          'User-Agent': ua,
          'Accept': 'text/html,application/xhtml+xml',
          'Accept-Language': 'en-US,en;q=0.9',
        },
      });
      clearTimeout(tid);
      if (!resp.ok) {
        console.warn(`[vin-parts] megazip HTTP ${resp.status} (attempt ${attempt})`);
        if (attempt < 2) { await sleep(1500); continue; }
        return [];
      }
      const html = await resp.text();
      return parseMegazipResults(html, partNumber);
    } catch (e) {
      clearTimeout(tid);
      console.warn(`[vin-parts] megazip fetch error (attempt ${attempt}):`, e);
      if (attempt < 2) await sleep(1500);
    }
  }
  return [];
}

serve(async (req) => {
  const origin = req.headers.get('Origin');
  const headers = corsHeaders(origin);

  if (req.method === 'OPTIONS') return new Response('ok', { headers });

  try {
    // 1. Config
    const supabaseUrl = Deno.env.get('SUPABASE_URL');
    const supabaseServiceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
    const supabaseAnonKey = Deno.env.get('SUPABASE_ANON_KEY');
    if (!supabaseUrl || !supabaseAnonKey) {
      return jsonResp({ error: 'Server configuration missing', code: 'CONFIG_ERROR' }, 500, headers);
    }

    // 2. Auth
    const authHeader = req.headers.get('Authorization') ?? '';
    const token = authHeader.replace(/^Bearer\s+/i, '');
    if (!token) return jsonResp({ error: 'Authentication required', code: 'UNAUTHORIZED' }, 401, headers);

    const anonClient = createClient(supabaseUrl, supabaseAnonKey);
    const { data: { user }, error: authError } = await anonClient.auth.getUser(token);
    if (authError || !user) {
      return jsonResp({ error: 'Invalid or expired token', code: 'UNAUTHORIZED' }, 401, headers);
    }

    // 2b. DB-backed atomic rate limit (fail-CLOSED)
    try {
      const userClient = createClient(supabaseUrl, supabaseAnonKey, {
        global: { headers: { Authorization: authHeader } },
        auth: { persistSession: false, autoRefreshToken: false },
      });
      const { data: roles, error: rolesError } = await userClient
        .from('user_company_roles')
        .select('company_id')
        .eq('user_id', user.id)
        .order('company_id')
        .limit(1);
      if (rolesError) throw rolesError;

      const companyId: string | undefined = roles?.[0]?.company_id;
      if (!companyId) {
        return jsonResp({ error: 'Rate limit exceeded. Please wait and try again.', code: 'RATE_LIMIT' }, 429, headers);
      }

      const { data: allowed, error: rpcError } = await userClient.rpc('check_rate_limit', {
        p_company_id: companyId,
        p_endpoint: `vin_parts:user:${user.id}`,
        p_max_requests: RATE_LIMIT.maxRequests,
        p_window_seconds: RATE_LIMIT.windowSeconds,
      });
      if (rpcError) throw rpcError;

      if (allowed !== true) {
        return jsonResp({ error: 'Rate limit exceeded. Please wait and try again.', code: 'RATE_LIMIT' }, 429, headers);
      }
    } catch (e) {
      console.error('[vin-parts] Rate-limit check failed (fail-CLOSED)', e);
      return jsonResp({ error: 'Rate limit unavailable, request rejected.', code: 'RATE_LIMIT' }, 429, headers);
    }

    // Service-role client for cache read/write (bypasses RLS)
    const svc = supabaseServiceKey
      ? createClient(supabaseUrl, supabaseServiceKey)
      : anonClient;

    // 3. Body
    let body: { action?: string; partNumber?: string };
    try { body = await req.json(); }
    catch { return jsonResp({ error: 'Invalid JSON body', code: 'INVALID_BODY' }, 400, headers); }

    if (body.action !== 'searchByPart' || !body.partNumber) {
      return jsonResp({ error: 'action=searchByPart + partNumber required', code: 'VALIDATION_ERROR' }, 400, headers);
    }

    const partNumber = String(body.partNumber).trim().toUpperCase();
    if (partNumber.length < 3) {
      return jsonResp({ parts: [], source: 'validation' }, 200, headers);
    }

    // 4. DB cache check (non-empty results only)
    let cachedRow: { id: string; raw_response: unknown; expires_at: string } | null = null;
    try {
      const { data } = await svc
        .from('ai_part_lookup_cache')
        .select('id, raw_response, expires_at')
        .eq('part_number', partNumber)
        .eq('brand', 'megazip')
        .eq('is_global', true)
        .maybeSingle();
      cachedRow = data ?? null;
    } catch {
      console.warn('[vin-parts] cache read failed — continuing without cache');
    }

    if (cachedRow?.raw_response && cachedRow.expires_at && new Date(cachedRow.expires_at) > new Date()) {
      const cachedParts = (cachedRow.raw_response as { parts?: MegazipPart[] }).parts ?? [];
      if (cachedParts.length > 0) {
        return jsonResp({ source: 'cache', parts: cachedParts }, 200, headers);
      }
    }

    // 5. Fetch from megazip
    const parts = await fetchMegazip(partNumber);

    // 6. Write / refresh cache ONLY when non-empty (never poison cache with empty results)
    if (parts.length > 0) {
      const expiresAt = new Date(Date.now() + CACHE_TTL_DAYS * 24 * 60 * 60 * 1000).toISOString();
      const writePromise = (async () => {
        try {
          if (cachedRow) {
            await svc
              .from('ai_part_lookup_cache')
              .update({ raw_response: { parts }, expires_at: expiresAt, hit_count: 0 })
              .eq('id', cachedRow.id);
          } else {
            await svc
              .from('ai_part_lookup_cache')
              .insert({
                part_number: partNumber,
                brand: 'megazip',
                is_global: true,
                company_id: null,
                raw_response: { parts },
                source_sites: ['megazip.net'],
                expires_at: expiresAt,
              });
          }
        } catch (e) {
          console.warn('[vin-parts] cache write failed — non-fatal:', e);
        }
      })();

      if (typeof EdgeRuntime !== 'undefined' && typeof EdgeRuntime.waitUntil === 'function') {
        EdgeRuntime.waitUntil(writePromise);
      } else {
        await writePromise;
      }
    }

    const source = parts.length > 0 ? 'megazip' : 'megazip_empty';
    return jsonResp({ source, parts }, 200, headers);

  } catch (err) {
    console.error('vin-parts error:', err);
    return jsonResp({ error: (err as Error).message || 'Internal error', code: 'INTERNAL_ERROR' }, 500, headers);
  }
});
