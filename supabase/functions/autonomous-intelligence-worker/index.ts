import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { createClient } from 'jsr:@supabase/supabase-js@2';

/**
 * autonomous-intelligence-worker
 * Browser-independent backend worker for the AI Inventory Intelligence System.
 * - Claims queued/retrying jobs via `fn_claim_next_autonomous_job` (FOR UPDATE SKIP LOCKED)
 * - Performs batched DB outcome verification against `stock_transfers` and `prc_purchase_orders`
 * - Guards job state updates with `locked_by = workerId` to prevent stale lock overwrites
 * - Marks failed/cancelled verifications with `outcome_verified_at` to prevent infinite re-escalation
 */

const ALLOWED_ORIGIN = Deno.env.get('ALLOWED_ORIGIN') ?? '';

const corsHeaders: Record<string, string> = {
  ...(ALLOWED_ORIGIN ? { 'Access-Control-Allow-Origin': ALLOWED_ORIGIN, Vary: 'Origin' } : {}),
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-worker-secret',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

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

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response(null, { status: 204, headers: corsHeaders });
  }

  try {
    const workerSecret = Deno.env.get('AUTONOMOUS_WORKER_SECRET')?.trim();
    if (!workerSecret) {
      return new Response(JSON.stringify({ error: 'Worker secret is not configured' }), {
        status: 500,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }
    const incoming = req.headers.get('x-worker-secret') ?? '';
    if (!(await safeEqual(incoming, workerSecret))) {
      return new Response(JSON.stringify({ error: 'Unauthorized worker secret' }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const supabase = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
    );

    const workerId = `worker-${crypto.randomUUID().slice(0, 8)}`;
    const { data: job, error: claimErr } = await supabase.rpc('fn_claim_next_autonomous_job', {
      p_worker_id: workerId,
      p_lock_timeout_seconds: 120,
    });

    if (claimErr) {
      return new Response(JSON.stringify({ ok: false, error: claimErr.message }), {
        status: 500,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    if (!job || !job.id) {
      return new Response(JSON.stringify({ ok: true, status: 'idle', message: 'No queued jobs' }), {
        status: 200,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const startMs = Date.now();
    const companyId = job.company_id as string;

    try {
      // 1) Run Phase 2 scheduled maintenance (stale recommendations + daily availability snapshot)
      if (job.job_type === 'snapshot_refresh' || job.job_type === 'full_orchestration') {
        const { data: maintData, error: maintErr } = await supabase.rpc('fn_run_scheduled_inventory_intelligence', {
          p_company_id: companyId,
        });
        if (maintErr) throw new Error(`Maintenance RPC failed: ${maintErr.message}`);
        const maintStatus = (maintData as { status?: string; error?: string } | null)?.status;
        if (maintStatus === 'skipped_locked') {
          throw new Error('Maintenance RPC skipped due to concurrent advisory lock; retrying');
        }
        if (maintStatus === 'failed') {
          throw new Error(`Maintenance RPC reported failure: ${(maintData as { error?: string } | null)?.error ?? 'unknown'}`);
        }
      }

      // 2) Batched DB outcome verification against stock_transfers & prc_purchase_orders
      const { data: executedRecs, error: recsErr } = await supabase
        .from('inv_intelligence_recommendations')
        .select('id, rec_type, linked_transfer_id, linked_po_id, lifecycle_state')
        .eq('company_id', companyId)
        .eq('status', 'executed')
        .neq('lifecycle_state', 'failed')
        .is('outcome_verified_at', null)
        .limit(50);
      if (recsErr) throw new Error(`Failed reading executed recommendations: ${recsErr.message}`);

      const recs = executedRecs ?? [];
      const transferIds = [...new Set(recs.filter(r => r.rec_type === 'transfer' && r.linked_transfer_id).map(r => r.linked_transfer_id as string))];
      const poIds = [...new Set(recs.filter(r => r.rec_type === 'purchase' && r.linked_po_id).map(r => r.linked_po_id as string))];

      const transferMap = new Map<string, { id: string; status: string; reversed_at: string | null }>();
      if (transferIds.length > 0) {
        const { data: trRows, error: trReadErr } = await supabase
          .from('stock_transfers')
          .select('id, status, reversed_at')
          .eq('company_id', companyId)
          .in('id', transferIds);
        if (trReadErr) throw new Error(`Failed reading stock_transfers: ${trReadErr.message}`);
        for (const tr of trRows ?? []) transferMap.set(tr.id as string, tr as { id: string; status: string; reversed_at: string | null });
      }

      const poMap = new Map<string, { po_id: string; status: string }>();
      if (poIds.length > 0) {
        const { data: poRows, error: poReadErr } = await supabase
          .from('prc_purchase_orders')
          .select('po_id, status')
          .eq('company_id', companyId)
          .in('po_id', poIds);
        if (poReadErr) throw new Error(`Failed reading prc_purchase_orders: ${poReadErr.message}`);
        for (const po of poRows ?? []) poMap.set(po.po_id as string, po as { po_id: string; status: string });
      }

      let verifiedCount = 0;
      let escalatedCount = 0;
      const nowIso = new Date().toISOString();

      for (const r of recs) {
        if (r.rec_type === 'transfer' && r.linked_transfer_id) {
          const tr = transferMap.get(r.linked_transfer_id as string);
          if (!tr || tr.reversed_at || tr.status === 'cancelled') {
            const { error: trFailErr } = await supabase
              .from('inv_intelligence_recommendations')
              .update({
                status: 'rejected',
                lifecycle_state: 'failed',
                outcome_verified_at: nowIso,
                last_error: 'Transfer missing, cancelled, or reversed in DB',
                outcome_notes: 'فشل التحقق: سند التحويل ملغى أو معكوس في قاعدة البيانات',
              })
              .eq('id', r.id)
              .eq('company_id', companyId);
            if (trFailErr) throw new Error(trFailErr.message);
            escalatedCount += 1;
          } else if (tr.status === 'completed' || tr.status === 'pending') {
            const { error: trOkErr } = await supabase
              .from('inv_intelligence_recommendations')
              .update({
                lifecycle_state: tr.status === 'completed' ? 'verified' : 'executed',
                outcome_verified_at: tr.status === 'completed' ? nowIso : null,
                outcome_notes: `حالة التحويل الفعلية في قاعدة البيانات: ${tr.status}`,
              })
              .eq('id', r.id)
              .eq('company_id', companyId);
            if (trOkErr) throw new Error(trOkErr.message);
            if (tr.status === 'completed') verifiedCount += 1;
          }
        } else if (r.rec_type === 'purchase' && r.linked_po_id) {
          const po = poMap.get(r.linked_po_id as string);
          if (!po || po.status === 'cancelled') {
            const { error: poFailErr } = await supabase
              .from('inv_intelligence_recommendations')
              .update({
                status: 'rejected',
                lifecycle_state: 'failed',
                outcome_verified_at: nowIso,
                last_error: 'Purchase order missing or cancelled in DB',
                outcome_notes: 'فشل التحقق: أمر الشراء ملغى أو غير موجود في قاعدة البيانات',
              })
              .eq('id', r.id)
              .eq('company_id', companyId);
            if (poFailErr) throw new Error(poFailErr.message);
            escalatedCount += 1;
          } else {
            const isReceived =
              po.status === 'fully_received' ||
              po.status === 'partially_received' ||
              po.status === 'closed';
            const { error: poOkErr } = await supabase
              .from('inv_intelligence_recommendations')
              .update({
                lifecycle_state: isReceived ? 'verified' : 'executed',
                outcome_verified_at: isReceived ? nowIso : null,
                outcome_notes: `حالة أمر الشراء الفعلية في قاعدة البيانات: ${po.status}`,
              })
              .eq('id', r.id)
              .eq('company_id', companyId);
            if (poOkErr) throw new Error(poOkErr.message);
            if (isReceived) verifiedCount += 1;
          }
        }
      }

      // 3) Log execution BEFORE marking job completed so a log failure never flips a completed job back
      const { error: logErr } = await supabase.from('inv_agent_execution_logs').insert({
        company_id: companyId,
        job_id: job.id,
        agent_id: 'operational_execution',
        status: escalatedCount > 0 ? 'warning' : 'healthy',
        items_scanned: recs.length,
        decisions_generated: verifiedCount,
        duration_ms: Date.now() - startMs,
        summary: `Job ${job.job_type}: ${verifiedCount} verified, ${escalatedCount} escalated`,
        error_details:
          escalatedCount > 0
            ? `تصعيد تشغيلي: تم رصد ${escalatedCount} عملية تحويل أو شراء ملغاة/فاشلة أثناء التحقق`
            : null,
      });
      if (logErr) console.error('[autonomous-intelligence-worker] log insert error:', logErr.message);

      // Guard job completion with locked_by = workerId to prevent stale lock overwrite
      const { error: jobDoneErr } = await supabase
        .from('inv_autonomous_jobs')
        .update({
          status: 'completed',
          locked_by: null,
          locked_at: null,
          completed_at: new Date().toISOString(),
        })
        .eq('id', job.id)
        .eq('locked_by', workerId);
      if (jobDoneErr) throw new Error(jobDoneErr.message);

      return new Response(
        JSON.stringify({ ok: true, jobId: job.id, verifiedCount, escalatedCount }),
        { status: 200, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    } catch (jobErr) {
      const msg = jobErr instanceof Error ? jobErr.message : String(jobErr);
      const nextStatus = job.attempts < job.max_attempts ? 'retrying' : 'failed';
      await supabase
        .from('inv_autonomous_jobs')
        .update({
          status: nextStatus,
          error_message: msg,
          locked_by: null,
          locked_at: null,
          next_retry_at: new Date(Date.now() + 60_000 * job.attempts).toISOString(),
        })
        .eq('id', job.id)
        .eq('locked_by', workerId);

      if (nextStatus === 'failed') {
        await supabase.from('inv_agent_execution_logs').insert({
          company_id: companyId,
          job_id: job.id,
          agent_id: 'operational_execution',
          status: 'error',
          items_scanned: 0,
          decisions_generated: 0,
          duration_ms: Date.now() - startMs,
          summary: `Job ${job.job_type} failed after ${job.attempts} attempts`,
          error_details: msg,
        });
      }

      return new Response(JSON.stringify({ ok: false, jobId: job.id, status: nextStatus, error: msg }), {
        status: 500,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }
  } catch (e) {
    return new Response(JSON.stringify({ error: (e as Error).message }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }
});
