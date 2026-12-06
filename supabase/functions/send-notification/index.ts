import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";
import { buildCorsHeaders } from "../_shared/cors.ts";
import { safeOutboundFetch, SsrfBlockedError } from "../_shared/ssrf.ts";

function getCorsHeaders(req: Request) {
    return buildCorsHeaders(req.headers.get('Origin'), {
        methods: 'POST, OPTIONS',
    });
}

function stripBase64DataUri(raw: string): string {
    const trimmed = raw.trim();
    if (!trimmed.startsWith('data:')) return trimmed;
    const commaIdx = trimmed.indexOf(',');
    return commaIdx >= 0 ? trimmed.slice(commaIdx + 1) : trimmed;
}

interface NotificationRequest {
    company_id: string;
    event_type: string;
    message: string;
    reference_id?: string;
    recipient_phone?: string;
    image_base64?: string; // NEW: base64 PNG for sending images
    document_base64?: string; // base64 XLSX/PDF for sending study documents
    document_name?: string;
    mime_type?: string;
}

// ---- Telegram: Text ----
async function sendTelegramText(botToken: string, chatId: string, message: string): Promise<{ ok: boolean; error?: string }> {
    try {
        const url = `https://api.telegram.org/bot${botToken}/sendMessage`;
        const res = await fetch(url, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ chat_id: chatId, text: message, parse_mode: 'HTML' }),
        });
        const data = await res.json();
        if (!data.ok) return { ok: false, error: data.description || 'Telegram API error' };
        return { ok: true };
    } catch (e) {
        return { ok: false, error: (e as Error).message };
    }
}

// ---- Telegram: Image (Photo) ----
async function sendTelegramPhoto(botToken: string, chatId: string, imageBase64: string, caption: string): Promise<{ ok: boolean; error?: string }> {
    try {
        const url = `https://api.telegram.org/bot${botToken}/sendPhoto`;
        const rawBase64 = stripBase64DataUri(imageBase64);
        const imageBytes = Uint8Array.from(atob(rawBase64), c => c.charCodeAt(0));
        const blob = new Blob([imageBytes], { type: 'image/png' });

        const formData = new FormData();
        formData.append('chat_id', chatId);
        formData.append('photo', blob, 'invoice.png');
        if (caption) formData.append('caption', caption.substring(0, 1024));

        const res = await fetch(url, { method: 'POST', body: formData });
        const data = await res.json();
        if (!data.ok) return { ok: false, error: data.description || 'Telegram Photo API error' };
        return { ok: true };
    } catch (e) {
        return { ok: false, error: (e as Error).message };
    }
}

// ---- Telegram: Document (XLSX / PDF) ----
async function sendTelegramDocument(
    botToken: string,
    chatId: string,
    docBase64: string,
    fileName: string,
    mimeType: string,
    caption: string
): Promise<{ ok: boolean; error?: string }> {
    try {
        const url = `https://api.telegram.org/bot${botToken}/sendDocument`;
        const rawBase64 = stripBase64DataUri(docBase64);
        const docBytes = Uint8Array.from(atob(rawBase64), c => c.charCodeAt(0));
        const blob = new Blob([docBytes], { type: mimeType || 'application/octet-stream' });

        const formData = new FormData();
        formData.append('chat_id', chatId);
        formData.append('document', blob, fileName || 'study.xlsx');
        if (caption) formData.append('caption', caption.substring(0, 1024));

        const res = await fetch(url, { method: 'POST', body: formData });
        const data = await res.json();
        if (!data.ok) return { ok: false, error: data.description || 'Telegram Document API error' };
        return { ok: true };
    } catch (e) {
        return { ok: false, error: (e as Error).message };
    }
}

// ---- WhatsApp: Text ----
async function sendWhatsAppText(
    apiUrl: string,
    apiKey: string,
    phone: string,
    message: string,
    referenceId?: string
): Promise<{ ok: boolean; error?: string }> {
    try {
        const cleanPhone = phone.replace(/[^0-9]/g, '');

        // 1. Evolution API / Evolution Go Support
        if (apiUrl.includes('evolution') || apiUrl.includes('/message/sendText') || apiUrl.includes(':8080')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            let endpoint = cleanUrl;
            if (!endpoint.includes('/message/sendText')) {
                const parts = cleanUrl.split('/');
                const lastSegment = parts[parts.length - 1];
                if (lastSegment && !lastSegment.includes(':') && !lastSegment.startsWith('http')) {
                    const base = cleanUrl.substring(0, cleanUrl.lastIndexOf('/'));
                    endpoint = `${base}/message/sendText/${lastSegment}`;
                } else {
                    endpoint = `${cleanUrl}/message/sendText/default`;
                }
            }

            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'apikey': apiKey,
                },
                body: JSON.stringify({
                    number: cleanPhone,
                    text: message,
                }),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                return { ok: false, error: `Evolution API error: ${res.status}` };
            }
            return { ok: true };
        }

        // 2. WASender API Support
        if (apiUrl.includes('wasender')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            const endpoint = cleanUrl.endsWith('/api/send-message') || cleanUrl.endsWith('/send-message')
                ? cleanUrl
                : `${cleanUrl}/api/send-message`;
            const authHeader = apiKey ? (apiKey.startsWith('Bearer ') ? apiKey : `Bearer ${apiKey}`) : undefined;
            const headers: Record<string, string> = { 'Content-Type': 'application/json' };
            if (authHeader) headers['Authorization'] = authHeader;
            if (apiKey) headers['x-api-key'] = apiKey;

            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers,
                body: JSON.stringify({
                    phone: cleanPhone,
                    to: cleanPhone,
                    message,
                    text: message,
                    reference_id: referenceId,
                }),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                return { ok: false, error: `WASender error: ${res.status}` };
            }
            return { ok: true };
        }

        // 2. UltraMsg Support
        if (apiUrl.includes('ultramsg.com')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            const endpoint = cleanUrl.endsWith('/messages/chat') ? cleanUrl : `${cleanUrl}/messages/chat`;
            const params = new URLSearchParams({
                token: apiKey,
                to: phone,
                body: message,
                priority: '5',
                referenceId: referenceId || '',
            });
            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                body: params.toString()
            });
            const data = await res.json().catch(() => null);
            if (!res.ok || (data?.sent !== 'true' && data?.sent !== true)) {
                return { ok: false, error: `UltraMsg error: ${res.status}` };
            }
            return { ok: true };
        }

        if (apiUrl.includes('api.callmebot.com')) {
            const url = `https://api.callmebot.com/whatsapp.php?phone=${encodeURIComponent(phone)}&text=${encodeURIComponent(message)}&apikey=${encodeURIComponent(apiKey)}`;
            const res = await safeOutboundFetch(url);
            if (!res.ok) return { ok: false, error: `CallMeBot error: ${res.status}` };
            return { ok: true };
        }

        const headers: Record<string, string> = { 'Content-Type': 'application/json', 'Authorization': `Bearer ${apiKey}` };
        let body: Record<string, unknown>;

        if (apiUrl.includes('graph.facebook.com')) {
            body = { messaging_product: 'whatsapp', to: phone, type: 'text', text: { body: message } };
        } else {
            body = { phone, message };
        }

        const res = await safeOutboundFetch(apiUrl, { method: 'POST', headers, body: JSON.stringify(body) });
        if (!res.ok) {
            return { ok: false, error: `WhatsApp API error: ${res.status}` };
        }
        return { ok: true };
    } catch (e) {
        if (e instanceof SsrfBlockedError) {
            return { ok: false, error: 'Blocked unsafe gateway URL' };
        }
        return { ok: false, error: (e as Error).message };
    }
}

// ---- WhatsApp: Image ----
async function sendWhatsAppImage(apiUrl: string, apiKey: string, phone: string, imageBase64: string, caption: string): Promise<{ ok: boolean; error?: string }> {
    try {
        const cleanPhone = phone.replace(/[^0-9]/g, '');
        const imageUri = imageBase64.startsWith('data:') ? imageBase64 : `data:image/png;base64,${imageBase64}`;

        // 1. Evolution API / Evolution Go Media Support
        if (apiUrl.includes('evolution') || apiUrl.includes('/message/sendMedia') || apiUrl.includes(':8080')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            let endpoint = cleanUrl;
            if (!endpoint.includes('/message/sendMedia')) {
                const parts = cleanUrl.split('/');
                const lastSegment = parts[parts.length - 1];
                if (lastSegment && !lastSegment.includes(':') && !lastSegment.startsWith('http')) {
                    const base = cleanUrl.substring(0, cleanUrl.lastIndexOf('/'));
                    endpoint = `${base}/message/sendMedia/${lastSegment}`;
                } else {
                    endpoint = `${cleanUrl}/message/sendMedia/default`;
                }
            }

            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'apikey': apiKey,
                },
                body: JSON.stringify({
                    number: cleanPhone,
                    media: imageUri,
                    mediatype: 'image',
                    caption,
                }),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
            }
            return { ok: true };
        }

        // 2. WASender Media Support
        if (apiUrl.includes('wasender')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            const endpoint = cleanUrl.endsWith('/api/send-media') || cleanUrl.endsWith('/send-media')
                ? cleanUrl
                : `${cleanUrl}/api/send-media`;
            const authHeader = apiKey ? (apiKey.startsWith('Bearer ') ? apiKey : `Bearer ${apiKey}`) : undefined;
            const headers: Record<string, string> = { 'Content-Type': 'application/json' };
            if (authHeader) headers['Authorization'] = authHeader;
            if (apiKey) headers['x-api-key'] = apiKey;

            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers,
                body: JSON.stringify({
                    phone: cleanPhone,
                    to: cleanPhone,
                    media: imageUri,
                    image: imageUri,
                    caption,
                }),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
            }
            return { ok: true };
        }

        // 2. UltraMsg Support
        if (apiUrl.includes('ultramsg.com')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            const endpoint = cleanUrl.endsWith('/messages/image') ? cleanUrl : `${cleanUrl}/messages/image`;
            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ token: apiKey, to: phone, image: imageUri, caption })
            });
            const data = await res.json().catch(() => null);
            if (!res.ok || (data?.sent !== 'true' && data?.sent !== true)) {
                return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
            }
            return { ok: true };
        }

        const rawImageBase64 = stripBase64DataUri(imageBase64);
        const imageBytes = Uint8Array.from(atob(rawImageBase64), c => c.charCodeAt(0));
        const blob = new Blob([imageBytes], { type: 'image/png' });

        if (apiUrl.includes('graph.facebook.com')) {
            // Meta Cloud API: first upload media, then send
            const baseApiUrl = apiUrl.substring(0, apiUrl.lastIndexOf('/messages'));
            const uploadUrl = `${baseApiUrl}/media`;

            const uploadForm = new FormData();
            uploadForm.append('file', blob, 'invoice.png');
            uploadForm.append('type', 'image/png');
            uploadForm.append('messaging_product', 'whatsapp');

            const uploadRes = await safeOutboundFetch(uploadUrl, {
                method: 'POST',
                headers: { 'Authorization': `Bearer ${apiKey}` },
                body: uploadForm
            });

            if (!uploadRes.ok) {
                return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
            }

            const uploadData = await uploadRes.json();
            const mediaId = uploadData.id;

            const headers: Record<string, string> = { 'Content-Type': 'application/json', 'Authorization': `Bearer ${apiKey}` };
            const body = {
                messaging_product: 'whatsapp',
                to: phone,
                type: 'image',
                image: { id: mediaId, caption: caption.substring(0, 1024) },
            };

            const sendRes = await safeOutboundFetch(apiUrl, { method: 'POST', headers, body: JSON.stringify(body) });
            if (!sendRes.ok) {
                return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
            }
            return { ok: true };
        }

        // Generic API: try multipart
        const formData = new FormData();
        formData.append('phone', phone);
        formData.append('caption', caption);
        formData.append('image', blob, 'invoice.png');

        const res = await safeOutboundFetch(apiUrl, {
            method: 'POST',
            headers: { 'Authorization': `Bearer ${apiKey}` },
            body: formData,
        });

        if (!res.ok) {
            return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
        }
        return { ok: true };
    } catch (e) {
        return await sendWhatsAppText(apiUrl, apiKey, phone, caption);
    }
}

// ---- WhatsApp: Document (PDF / XLSX) ----
async function sendWhatsAppDocument(
    apiUrl: string,
    apiKey: string,
    phone: string,
    docBase64: string,
    fileName: string,
    mimeType: string,
    caption: string
): Promise<{ ok: boolean; error?: string }> {
    try {
        const cleanPhone = phone.replace(/[^0-9]/g, '');
        const resolvedMime = mimeType || 'application/pdf';
        const resolvedName = fileName || 'document.pdf';
        const rawBase64 = docBase64.includes(',') ? docBase64.split(',')[1] ?? docBase64 : docBase64;
        const dataUri = docBase64.startsWith('data:')
            ? docBase64
            : `data:${resolvedMime};base64,${rawBase64}`;

        // 1. Evolution API / Evolution Go Document Support
        if (apiUrl.includes('evolution') || apiUrl.includes('/message/sendMedia') || apiUrl.includes(':8080')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            let endpoint = cleanUrl;
            if (!endpoint.includes('/message/sendMedia')) {
                const parts = cleanUrl.split('/');
                const lastSegment = parts[parts.length - 1];
                if (lastSegment && !lastSegment.includes(':') && !lastSegment.startsWith('http')) {
                    const base = cleanUrl.substring(0, cleanUrl.lastIndexOf('/'));
                    endpoint = `${base}/message/sendMedia/${lastSegment}`;
                } else {
                    endpoint = `${cleanUrl}/message/sendMedia/default`;
                }
            }

            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'apikey': apiKey,
                },
                body: JSON.stringify({
                    number: cleanPhone,
                    mediatype: 'document',
                    mimetype: resolvedMime,
                    fileName: resolvedName,
                    media: rawBase64,
                    caption,
                }),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                return { ok: false, error: `Evolution document API error: ${res.status}` };
            }
            return { ok: true };
        }

        // 2. WASender Document Support
        if (apiUrl.includes('wasender')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            const endpoint = cleanUrl.endsWith('/api/send-media') || cleanUrl.endsWith('/send-media')
                ? cleanUrl
                : `${cleanUrl}/api/send-media`;
            const authHeader = apiKey ? (apiKey.startsWith('Bearer ') ? apiKey : `Bearer ${apiKey}`) : undefined;
            const headers: Record<string, string> = { 'Content-Type': 'application/json' };
            if (authHeader) headers['Authorization'] = authHeader;
            if (apiKey) headers['x-api-key'] = apiKey;

            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers,
                body: JSON.stringify({
                    phone: cleanPhone,
                    to: cleanPhone,
                    documentUrl: dataUri,
                    media: dataUri,
                    fileName: resolvedName,
                    mimetype: resolvedMime,
                    caption,
                }),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                return { ok: false, error: `WASender document error: ${res.status}` };
            }
            return { ok: true };
        }

        // 3. UltraMsg Document Support
        if (apiUrl.includes('ultramsg.com')) {
            const cleanUrl = apiUrl.replace(/\/+$/, '');
            const endpoint = cleanUrl.endsWith('/messages/document') ? cleanUrl : `${cleanUrl}/messages/document`;
            const params = new URLSearchParams({
                token: apiKey,
                to: phone,
                filename: resolvedName,
                document: rawBase64,
                caption,
            });
            const res = await safeOutboundFetch(endpoint, {
                method: 'POST',
                headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                body: params.toString(),
            });
            const data = await res.json().catch(() => null);
            if (!res.ok || (data?.sent !== 'true' && data?.sent !== true)) {
                return { ok: false, error: `UltraMsg document error: ${res.status}` };
            }
            return { ok: true };
        }

        const docBytes = Uint8Array.from(atob(rawBase64), c => c.charCodeAt(0));
        const blob = new Blob([docBytes], { type: resolvedMime });

        // 4. Meta Cloud API Document Support
        if (apiUrl.includes('graph.facebook.com')) {
            const baseApiUrl = apiUrl.substring(0, apiUrl.lastIndexOf('/messages'));
            const uploadUrl = `${baseApiUrl}/media`;

            const uploadForm = new FormData();
            uploadForm.append('file', blob, resolvedName);
            uploadForm.append('type', resolvedMime);
            uploadForm.append('messaging_product', 'whatsapp');

            const uploadRes = await safeOutboundFetch(uploadUrl, {
                method: 'POST',
                headers: { 'Authorization': `Bearer ${apiKey}` },
                body: uploadForm,
            });
            if (!uploadRes.ok) {
                return { ok: false, error: `Meta media upload error: ${uploadRes.status}` };
            }

            const uploadData = await uploadRes.json();
            const mediaId = uploadData.id;

            const sendRes = await safeOutboundFetch(apiUrl, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'Authorization': `Bearer ${apiKey}` },
                body: JSON.stringify({
                    messaging_product: 'whatsapp',
                    to: phone,
                    type: 'document',
                    document: {
                        id: mediaId,
                        filename: resolvedName,
                        caption: caption.substring(0, 1024),
                    },
                }),
            });
            if (!sendRes.ok) {
                return { ok: false, error: `Meta document send error: ${sendRes.status}` };
            }
            return { ok: true };
        }

        // 5. Generic Multipart Upload
        const formData = new FormData();
        formData.append('phone', phone);
        formData.append('caption', caption);
        formData.append('filename', resolvedName);
        formData.append('document', blob, resolvedName);

        const res = await safeOutboundFetch(apiUrl, {
            method: 'POST',
            headers: { 'Authorization': `Bearer ${apiKey}` },
            body: formData,
        });
        if (!res.ok) {
            return { ok: false, error: `WhatsApp document API error: ${res.status}` };
        }
        return { ok: true };
    } catch (e) {
        if (e instanceof SsrfBlockedError) {
            return { ok: false, error: 'Blocked unsafe gateway URL' };
        }
        return { ok: false, error: (e as Error).message };
    }
}

Deno.serve(async (req: Request) => {
    const cors = getCorsHeaders(req);
    if (req.method === 'OPTIONS') {
        return new Response('ok', { headers: cors });
    }

    try {
        const supabaseUrl = Deno.env.get('SUPABASE_URL')!;
        const supabaseServiceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
        const supabaseAnonKey = Deno.env.get('SUPABASE_ANON_KEY')!;

        // Service client for DB operations bypassing RLS
        const supabase = createClient(supabaseUrl, supabaseServiceKey);

        const authHeader = req.headers.get('Authorization');
        if (!authHeader) {
            return new Response(JSON.stringify({ error: 'Missing Authorization header' }), {
                status: 401,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        // User client to run queries under user context
        const userSupabase = createClient(supabaseUrl, supabaseAnonKey, {
            global: { headers: { Authorization: authHeader } }
        });

        const { data: { user }, error: authErr } = await userSupabase.auth.getUser();
        if (authErr || !user) {
            return new Response(JSON.stringify({ error: 'Unauthorized' }), {
                status: 401,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        const bodyText = await req.text();
        if (!bodyText) {
            return new Response(JSON.stringify({ error: 'Request body is empty' }), {
                status: 400,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        let parsedReq: NotificationRequest;
        try {
            parsedReq = JSON.parse(bodyText) as NotificationRequest;
        } catch {
            return new Response(JSON.stringify({ error: 'Invalid JSON in request body' }), {
                status: 400,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }
        const { company_id, event_type, message, reference_id, recipient_phone, image_base64, document_base64, document_name, mime_type } = parsedReq;

        if (!company_id || !event_type || !message) {
            return new Response(JSON.stringify({ error: 'Missing required fields' }), {
                status: 400,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        // Size guard: caps memory use and prevents oversized payload DoS.
        if (image_base64 && image_base64.length > 2_800_000) {
            return new Response(JSON.stringify({ error: 'Image payload too large (max ~2MB)' }), {
                status: 413,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }
        if (document_base64 && document_base64.length > 4_200_000) {
            return new Response(JSON.stringify({ error: 'Document payload too large (max ~3MB)' }), {
                status: 413,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        // Authorization check: Verify caller belongs to company_id with an authorized role.
        const { data: roleCheck, error: roleError } = await userSupabase
            .from('user_company_roles')
            .select('id, role')
            .eq('company_id', company_id)
            .eq('user_id', user.id)
            .in('role', ['owner', 'admin', 'manager', 'accountant', 'sales', 'cashier'])
            .limit(1)
            .maybeSingle();

        if (roleError || !roleCheck) {
            return new Response(JSON.stringify({ error: 'Forbidden: Insufficient permissions for this company' }), {
                status: 403,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        // Rate limiting: 60 requests per minute (fail-closed)
        const { data: isAllowed, error: rateError } = await userSupabase.rpc('check_rate_limit', {
            p_company_id: company_id,
            p_endpoint: 'send-notification',
            p_max_requests: 60,
            p_window_seconds: 60
        });

        if (rateError) {
            console.error('Rate limit error:', rateError);
            return new Response(JSON.stringify({ error: 'Service temporarily unavailable' }), {
                status: 503,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        } else if (isAllowed !== true) {
            return new Response(JSON.stringify({ error: 'Too Many Requests: Rate limit exceeded' }), {
                status: 429,
                headers: { ...cors, 'Content-Type': 'application/json', 'Retry-After': '60' },
            });
        }

        // Proceed as normal using service client for configurations and logging
        const { data: config, error: configError } = await supabase
            .from('messaging_config')
            .select('*')
            .eq('company_id', company_id)
            .single();

        if (configError || !config) {
            return new Response(JSON.stringify({ error: 'Messaging not configured for this company' }), {
                status: 404,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        const eventToggleMap: Record<string, string> = {
            sale: 'notify_on_sale',
            purchase: 'notify_on_purchase',
            bond: 'notify_on_payment_bond',
            expense: 'notify_on_expense',
            stock_transfer: 'notify_on_stock_transfer',
            low_stock: 'notify_on_low_stock',
        };

        const explicitRecipient =
            typeof recipient_phone === 'string' && recipient_phone.trim() !== ''
                ? recipient_phone.trim()
                : '';

        if (event_type !== 'test' && event_type !== 'share' && !explicitRecipient) {
            const toggleField = eventToggleMap[event_type];
            if (toggleField && !config[toggleField]) {
                return new Response(JSON.stringify({ message: `Notifications disabled for ${event_type}` }), {
                    status: 200,
                    headers: { ...cors, 'Content-Type': 'application/json' },
                });
            }
        }

        const results: { channel: string; success: boolean; error?: string }[] = [];

        // ===== TELEGRAM =====
        // When sending a direct customer WhatsApp message (explicitRecipient set),
        // never broadcast customer statements/debt reminders to the internal Telegram group.
        if (!explicitRecipient && config.telegram_enabled && config.telegram_bot_token && config.telegram_chat_id) {
            let telegramResult;
            if (document_base64) {
                telegramResult = await sendTelegramDocument(
                    config.telegram_bot_token,
                    config.telegram_chat_id,
                    document_base64,
                    document_name || 'inventory_study.xlsx',
                    mime_type || 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
                    message
                );
            } else if (image_base64) {
                telegramResult = await sendTelegramPhoto(config.telegram_bot_token, config.telegram_chat_id, image_base64, message);
            } else {
                telegramResult = await sendTelegramText(config.telegram_bot_token, config.telegram_chat_id, message);
            }
            results.push({ channel: 'telegram', success: telegramResult.ok, error: telegramResult.error });

            await supabase.from('notification_log').insert({
                company_id,
                channel: 'telegram',
                event_type,
                message: document_base64
                    ? `[DOCUMENT: ${document_name || 'study'}] ${message.substring(0, 180)}`
                    : image_base64
                      ? `[IMAGE] ${message.substring(0, 200)}`
                      : message,
                status: telegramResult.ok ? 'sent' : 'failed',
                error_message: telegramResult.error || null,
                reference_id: reference_id || null,
            });
        }

        // ===== WHATSAPP =====
        const whatsappTargetPhone = explicitRecipient || config.whatsapp_phone;
        if (explicitRecipient && (!config.whatsapp_enabled || !config.whatsapp_api_url || !config.whatsapp_api_key)) {
            results.push({
                channel: 'whatsapp',
                success: false,
                error: 'WhatsApp gateway is not configured or disabled for this company',
            });
        } else if (config.whatsapp_enabled && config.whatsapp_api_url && config.whatsapp_api_key && whatsappTargetPhone) {
            let whatsappResult;
            if (document_base64) {
                whatsappResult = await sendWhatsAppDocument(
                    config.whatsapp_api_url,
                    config.whatsapp_api_key,
                    whatsappTargetPhone,
                    document_base64,
                    document_name || 'document.pdf',
                    mime_type || 'application/pdf',
                    message
                );
            } else if (image_base64) {
                whatsappResult = await sendWhatsAppImage(config.whatsapp_api_url, config.whatsapp_api_key, whatsappTargetPhone, image_base64, message);
            } else {
                whatsappResult = await sendWhatsAppText(config.whatsapp_api_url, config.whatsapp_api_key, whatsappTargetPhone, message, reference_id);
            }
            results.push({ channel: 'whatsapp', success: whatsappResult.ok, error: whatsappResult.error });

            await supabase.from('notification_log').insert({
                company_id,
                channel: 'whatsapp',
                event_type,
                message: document_base64
                    ? `[DOCUMENT: ${document_name || 'document.pdf'}] ${message.substring(0, 180)}`
                    : image_base64
                      ? `[IMAGE] ${message.substring(0, 200)}`
                      : message,
                status: whatsappResult.ok ? 'sent' : 'failed',
                error_message: whatsappResult.error || null,
                reference_id: reference_id || null,
            });
        }

        if (results.length === 0) {
            return new Response(JSON.stringify({ message: 'No channels enabled' }), {
                status: 200,
                headers: { ...cors, 'Content-Type': 'application/json' },
            });
        }

        return new Response(JSON.stringify({ results }), {
            status: 200,
            headers: { ...cors, 'Content-Type': 'application/json' },
        });
    } catch (e) {
        const errorMsg = e instanceof Error ? e.message : 'Unknown error';
        return new Response(JSON.stringify({ error: errorMsg }), {
            status: 500,
            headers: { ...getCorsHeaders(req), 'Content-Type': 'application/json' },
        });
    }
});
