-- =============================================================================
-- Wave 82: Inventory Intelligence Council Deep Remediation (P0/P1/Live Drift)
-- Fixes:
--   1. Live Schema Drift: Phase 4 tables/columns (inv_autonomous_jobs,
--      inv_agent_execution_logs, inv_decision_audit_trail,
--      intelligence_dispatch_logs, lifecycle_state, idempotency_key)
--   2. Role-hardened RLS policies on all inv_* tables (no viewer/cashier writes)
--   3. fn_run_scheduled_inventory_intelligence: tenant auth check, per-company
--      advisory lock, COALESCE on reserved/damaged, active products/warehouses,
--      non-rollback failure logging, + pg_cron daily schedule
--   4. fn_create_ai_purchase_order_atomic: base-currency 5,000 gate,
--      advisory-lock idempotency (zero 23505 race), is_approved check,
--      consistent replay payload
--   5. NEW fn_execute_ai_stock_transfer_atomic: single ACID transaction with
--      p_idempotency_key, RBAC, negative-stock veto, transfer + rec + audit
--   6. fn_transition_intelligence_decision: state-machine guard + status sync
--   7. fn_enqueue_autonomous_job & fn_claim_next_autonomous_job
--   8. fn_get_inventory_intelligence_snapshot / summary / products_page:
--      fn_to_base_amount currency normalization, 'return_sale', p.size,
--      customer_demand, prc_supplier_id, LEFT JOIN branch fix, ILIKE escaping
--   9. ai_inventory_intelligence: status/return/service/available-stock fixes
--  10. Missing FK & performance indexes
-- =============================================================================

-- 1. Schema extensions & Phase 4 tables (idempotent)
ALTER TABLE public.inv_intelligence_recommendations
  ADD COLUMN IF NOT EXISTS idempotency_key text,
  ADD COLUMN IF NOT EXISTS agent_id text DEFAULT 'operational_execution',
  ADD COLUMN IF NOT EXISTS lifecycle_state text NOT NULL DEFAULT 'awaiting_approval',
  ADD COLUMN IF NOT EXISTS risk_level text NOT NULL DEFAULT 'medium',
  ADD COLUMN IF NOT EXISTS expected_financial_impact numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS outcome_verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS outcome_notes text,
  ADD COLUMN IF NOT EXISTS retry_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_error text;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'inv_intel_recs_lifecycle_state_check'
      AND conrelid = 'public.inv_intelligence_recommendations'::regclass
  ) THEN
    ALTER TABLE public.inv_intelligence_recommendations
      ADD CONSTRAINT inv_intel_recs_lifecycle_state_check
      CHECK (lifecycle_state IN (
        'detected', 'analyzed', 'recommended', 'awaiting_approval',
        'approved', 'executed', 'verified', 'closed',
        'rejected', 'postponed', 'cancelled', 'failed', 'retrying'
      ));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'inv_intel_recs_risk_level_check'
      AND conrelid = 'public.inv_intelligence_recommendations'::regclass
  ) THEN
    ALTER TABLE public.inv_intelligence_recommendations
      ADD CONSTRAINT inv_intel_recs_risk_level_check
      CHECK (risk_level IN ('critical', 'high', 'medium', 'low'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'inv_intel_recs_linked_po_fk'
      AND conrelid = 'public.inv_intelligence_recommendations'::regclass
  ) THEN
    ALTER TABLE public.inv_intelligence_recommendations
      ADD CONSTRAINT inv_intel_recs_linked_po_fk
      FOREIGN KEY (linked_po_id) REFERENCES public.prc_purchase_orders(po_id) ON DELETE SET NULL;
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS uq_inv_intel_recs_company_idempotency
  ON public.inv_intelligence_recommendations (company_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_inv_intel_recs_product_id
  ON public.inv_intelligence_recommendations (product_id);

CREATE INDEX IF NOT EXISTS idx_inv_intel_recs_run_id
  ON public.inv_intelligence_recommendations (run_id);

CREATE INDEX IF NOT EXISTS idx_inv_intel_recs_linked_po_id
  ON public.inv_intelligence_recommendations (linked_po_id)
  WHERE linked_po_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_inv_intel_recs_unverified_exec
  ON public.inv_intelligence_recommendations (company_id, status)
  WHERE outcome_verified_at IS NULL AND status = 'executed';

CREATE INDEX IF NOT EXISTS idx_inv_demand_forecasts_run_id
  ON public.inv_demand_forecasts (run_id);

ALTER TABLE public.prc_purchase_orders
  ADD COLUMN IF NOT EXISTS idempotency_key text,
  ADD COLUMN IF NOT EXISTS idempotency_payload_hash text;

CREATE UNIQUE INDEX IF NOT EXISTS uq_prc_po_company_idempotency
  ON public.prc_purchase_orders (company_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

ALTER TABLE public.stock_transfers
  ADD COLUMN IF NOT EXISTS idempotency_key text;

CREATE UNIQUE INDEX IF NOT EXISTS uq_stock_transfers_company_idempotency
  ON public.stock_transfers (company_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.inv_autonomous_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  job_type text NOT NULL CHECK (job_type IN ('full_orchestration', 'outcome_verification', 'snapshot_refresh')),
  status text NOT NULL DEFAULT 'queued'
    CHECK (status IN ('queued', 'running', 'completed', 'failed', 'retrying', 'cancelled')),
  idempotency_key text NOT NULL,
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 3,
  locked_by text,
  locked_at timestamptz,
  timeout_at timestamptz,
  next_retry_at timestamptz DEFAULT now(),
  error_message text,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  CONSTRAINT uq_inv_autonomous_jobs_idempotency UNIQUE (company_id, idempotency_key)
);

CREATE INDEX IF NOT EXISTS idx_inv_autonomous_jobs_claim
  ON public.inv_autonomous_jobs (status, next_retry_at, created_at);

CREATE INDEX IF NOT EXISTS idx_inv_autonomous_jobs_running_timeout
  ON public.inv_autonomous_jobs (status, timeout_at)
  WHERE status = 'running';

CREATE TABLE IF NOT EXISTS public.inv_agent_execution_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  job_id uuid REFERENCES public.inv_autonomous_jobs(id) ON DELETE SET NULL,
  agent_id text NOT NULL,
  status text NOT NULL CHECK (status IN ('healthy', 'warning', 'error')),
  items_scanned integer NOT NULL DEFAULT 0,
  decisions_generated integer NOT NULL DEFAULT 0,
  duration_ms integer NOT NULL DEFAULT 0,
  summary text,
  error_details text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_inv_agent_logs_company_created
  ON public.inv_agent_execution_logs (company_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.inv_decision_audit_trail (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  recommendation_id uuid NOT NULL REFERENCES public.inv_intelligence_recommendations(id) ON DELETE CASCADE,
  from_state text NOT NULL,
  to_state text NOT NULL,
  actor_id uuid REFERENCES auth.users(id),
  reason text,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_inv_decision_audit_rec
  ON public.inv_decision_audit_trail (company_id, recommendation_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.intelligence_dispatch_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  channel text NOT NULL CHECK (channel IN ('whatsapp', 'telegram', 'email', 'pdf', 'excel')),
  scope text NOT NULL,
  recipient text,
  status text NOT NULL DEFAULT 'sent',
  payload_summary jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_by uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_intel_dispatch_company_created
  ON public.intelligence_dispatch_logs (company_id, created_at DESC);

-- =============================================================================
-- 2. Role-Hardened RLS Policies on All Inventory Intelligence Tables
-- =============================================================================
-- Helper inline predicate for privileged write roles:
-- owner, admin, manager, branch_manager, accountant, procurement, inventory_manager

-- 2a. Engine-owned & audit tables: SELECT-only for authenticated company members
DO $$
DECLARE
  v_tbl text;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    'inv_daily_availability_snapshots',
    'inv_scheduled_jobs_log',
    'inv_autonomous_jobs',
    'inv_agent_execution_logs',
    'inv_decision_audit_trail'
  ]
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_tbl);
    EXECUTE format('REVOKE INSERT, UPDATE, DELETE ON TABLE public.%I FROM anon, authenticated', v_tbl);
    EXECUTE format('GRANT SELECT ON TABLE public.%I TO authenticated', v_tbl);
  END LOOP;
END $$;

DROP POLICY IF EXISTS inv_daily_avail_company_policy ON public.inv_daily_availability_snapshots;
CREATE POLICY inv_daily_avail_company_policy ON public.inv_daily_availability_snapshots
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

DROP POLICY IF EXISTS inv_sched_jobs_company_policy ON public.inv_scheduled_jobs_log;
CREATE POLICY inv_sched_jobs_company_policy ON public.inv_scheduled_jobs_log
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

DROP POLICY IF EXISTS inv_autonomous_jobs_company_isolation ON public.inv_autonomous_jobs;
CREATE POLICY inv_autonomous_jobs_company_isolation ON public.inv_autonomous_jobs
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

DROP POLICY IF EXISTS inv_agent_logs_company_isolation ON public.inv_agent_execution_logs;
CREATE POLICY inv_agent_logs_company_isolation ON public.inv_agent_execution_logs
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

DROP POLICY IF EXISTS inv_decision_audit_company_isolation ON public.inv_decision_audit_trail;
CREATE POLICY inv_decision_audit_company_isolation ON public.inv_decision_audit_trail
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

-- 2b. Dispatch logs: SELECT + INSERT for authenticated company members
ALTER TABLE public.intelligence_dispatch_logs ENABLE ROW LEVEL SECURITY;
REVOKE UPDATE, DELETE ON TABLE public.intelligence_dispatch_logs FROM anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.intelligence_dispatch_logs TO authenticated;

DROP POLICY IF EXISTS intel_dispatch_select_policy ON public.intelligence_dispatch_logs;
CREATE POLICY intel_dispatch_select_policy ON public.intelligence_dispatch_logs
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

DROP POLICY IF EXISTS intel_dispatch_insert_policy ON public.intelligence_dispatch_logs;
CREATE POLICY intel_dispatch_insert_policy ON public.intelligence_dispatch_logs
  FOR INSERT TO authenticated
  WITH CHECK (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));

-- 2c. Config, Runs, Forecasts, Evaluations, Recommendations:
--     SELECT for all company members; INSERT/UPDATE/DELETE strictly for privileged roles
DO $$
DECLARE
  v_tbl text;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    'inv_intelligence_config',
    'inv_intelligence_runs',
    'inv_demand_forecasts',
    'inv_model_evaluations',
    'inv_intelligence_recommendations'
  ]
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_tbl);
  END LOOP;
END $$;

DROP POLICY IF EXISTS inv_intelligence_config_company_policy ON public.inv_intelligence_config;
DROP POLICY IF EXISTS inv_intelligence_config_select_policy ON public.inv_intelligence_config;
DROP POLICY IF EXISTS inv_intelligence_config_write_policy ON public.inv_intelligence_config;
CREATE POLICY inv_intelligence_config_select_policy ON public.inv_intelligence_config
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));
CREATE POLICY inv_intelligence_config_write_policy ON public.inv_intelligence_config
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_intelligence_config.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager')
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_intelligence_config.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager')
    )
  );

DROP POLICY IF EXISTS inv_intelligence_runs_company_policy ON public.inv_intelligence_runs;
DROP POLICY IF EXISTS inv_intelligence_runs_select_policy ON public.inv_intelligence_runs;
DROP POLICY IF EXISTS inv_intelligence_runs_write_policy ON public.inv_intelligence_runs;
CREATE POLICY inv_intelligence_runs_select_policy ON public.inv_intelligence_runs
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));
CREATE POLICY inv_intelligence_runs_write_policy ON public.inv_intelligence_runs
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_intelligence_runs.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_intelligence_runs.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  );

DROP POLICY IF EXISTS inv_demand_forecasts_company_policy ON public.inv_demand_forecasts;
DROP POLICY IF EXISTS inv_demand_forecasts_select_policy ON public.inv_demand_forecasts;
DROP POLICY IF EXISTS inv_demand_forecasts_write_policy ON public.inv_demand_forecasts;
CREATE POLICY inv_demand_forecasts_select_policy ON public.inv_demand_forecasts
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));
CREATE POLICY inv_demand_forecasts_write_policy ON public.inv_demand_forecasts
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_demand_forecasts.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_demand_forecasts.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  );

DROP POLICY IF EXISTS inv_model_evaluations_company_policy ON public.inv_model_evaluations;
DROP POLICY IF EXISTS inv_model_evaluations_select_policy ON public.inv_model_evaluations;
DROP POLICY IF EXISTS inv_model_evaluations_write_policy ON public.inv_model_evaluations;
CREATE POLICY inv_model_evaluations_select_policy ON public.inv_model_evaluations
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));
CREATE POLICY inv_model_evaluations_write_policy ON public.inv_model_evaluations
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_model_evaluations.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_model_evaluations.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  );

DROP POLICY IF EXISTS inv_intelligence_recommendations_company_policy ON public.inv_intelligence_recommendations;
DROP POLICY IF EXISTS inv_intelligence_recommendations_select_policy ON public.inv_intelligence_recommendations;
DROP POLICY IF EXISTS inv_intelligence_recommendations_write_policy ON public.inv_intelligence_recommendations;
CREATE POLICY inv_intelligence_recommendations_select_policy ON public.inv_intelligence_recommendations
  FOR SELECT TO authenticated
  USING (public.is_super_admin() OR company_id IN (SELECT public.get_auth_companies()));
CREATE POLICY inv_intelligence_recommendations_write_policy ON public.inv_intelligence_recommendations
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_intelligence_recommendations.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = inv_intelligence_recommendations.company_id
        AND lower(ucr.role) IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement', 'inventory_manager')
    )
  );

-- =============================================================================
-- 3. Harden fn_run_scheduled_inventory_intelligence + Schedule pg_cron
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_run_scheduled_inventory_intelligence(
  p_company_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_claims          text;
  v_is_service_role boolean := false;
  v_auth_uid        uuid := auth.uid();
  v_role            text;
  v_locked          boolean;
  v_log_id          uuid;
  v_stale_count     integer := 0;
  v_snap_count      integer := 0;
  v_attempt         integer := 1;
BEGIN
  v_claims := current_setting('request.jwt.claims', true);
  IF current_user IN ('postgres', 'service_role', 'supabase_admin')
     OR (v_claims IS NOT NULL AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
  THEN
    v_is_service_role := true;
  END IF;

  IF NOT v_is_service_role AND NOT public.is_super_admin() THEN
    IF p_company_id IS NULL THEN
      RAISE EXCEPTION 'access_denied: p_company_id مطلوب عند الاستدعاء من مستخدم';
    END IF;
    PERFORM public.fn_assert_company_access(p_company_id);
    SELECT lower(ucr.role) INTO v_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_auth_uid AND ucr.company_id = p_company_id
    LIMIT 1;
    IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'manager') THEN
      RAISE EXCEPTION 'access_denied: صلاحيتك (%) لا تسمح بتشغيل الصيانة المجدولة', COALESCE(v_role, 'none');
    END IF;
  END IF;

  v_locked := pg_try_advisory_xact_lock(
    hashtext('inv_intelligence_scheduled_job:' || COALESCE(p_company_id::text, 'ALL'))
  );
  IF NOT v_locked THEN
    INSERT INTO public.inv_scheduled_jobs_log (company_id, job_name, status, completed_at, error_message)
    VALUES (p_company_id, 'inv_intelligence_maintenance', 'skipped_locked', now(), 'Another job instance holds advisory lock');
    RETURN jsonb_build_object('status', 'skipped_locked');
  END IF;

  SELECT COALESCE(MAX(attempt_count), 0) + 1 INTO v_attempt
  FROM public.inv_scheduled_jobs_log
  WHERE job_name = 'inv_intelligence_maintenance'
    AND status = 'failed'
    AND started_at >= CURRENT_DATE::timestamptz
    AND (p_company_id IS NULL OR company_id = p_company_id);

  INSERT INTO public.inv_scheduled_jobs_log (company_id, job_name, status, attempt_count)
  VALUES (p_company_id, 'inv_intelligence_maintenance', 'running', v_attempt)
  RETURNING id INTO v_log_id;

  BEGIN
    WITH updated_recs AS (
      UPDATE public.inv_intelligence_recommendations
      SET
        status = 'postponed',
        lifecycle_state = 'postponed',
        decision_reason = COALESCE(decision_reason, 'توصية قديمة انتهت صلاحيتها تلقائياً (>7 أيام)'),
        updated_at = now()
      WHERE status = 'pending'
        AND created_at < now() - interval '7 days'
        AND (p_company_id IS NULL OR company_id = p_company_id)
      RETURNING id
    )
    SELECT count(*) INTO v_stale_count FROM updated_recs;

    WITH inserted_snaps AS (
      INSERT INTO public.inv_daily_availability_snapshots (
        company_id, product_id, warehouse_id, snapshot_date,
        physical_qty, reserved_qty, damaged_qty, available_qty
      )
      SELECT
        ps.company_id,
        ps.product_id,
        ps.warehouse_id,
        CURRENT_DATE,
        COALESCE(ps.quantity, 0),
        GREATEST(0, COALESCE(ps.reserved_quantity, 0)),
        GREATEST(0, COALESCE(ps.damaged_quantity, 0)),
        GREATEST(0, COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)))
      FROM public.product_stock ps
      JOIN public.products p ON p.id = ps.product_id AND p.deleted_at IS NULL AND COALESCE(p.item_type, 'stock') <> 'service'
      JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
      WHERE (p_company_id IS NULL OR ps.company_id = p_company_id)
      ON CONFLICT (company_id, product_id, warehouse_id, snapshot_date)
      DO UPDATE SET
        physical_qty = EXCLUDED.physical_qty,
        reserved_qty = EXCLUDED.reserved_qty,
        damaged_qty = EXCLUDED.damaged_qty,
        available_qty = EXCLUDED.available_qty
      RETURNING id
    )
    SELECT count(*) INTO v_snap_count FROM inserted_snaps;

    UPDATE public.inv_scheduled_jobs_log
    SET
      status = 'completed',
      stale_recommendations_marked = v_stale_count,
      snapshots_captured = v_snap_count,
      completed_at = now()
    WHERE id = v_log_id;

    RETURN jsonb_build_object(
      'status', 'completed',
      'attempt_count', v_attempt,
      'stale_marked', v_stale_count,
      'snapshots_captured', v_snap_count
    );
  EXCEPTION WHEN OTHERS THEN
    UPDATE public.inv_scheduled_jobs_log
    SET status = 'failed', error_message = SQLERRM, completed_at = now()
    WHERE id = v_log_id;
    RETURN jsonb_build_object(
      'status', 'failed',
      'attempt_count', v_attempt,
      'error', SQLERRM
    );
  END;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_run_scheduled_inventory_intelligence(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_run_scheduled_inventory_intelligence(uuid) TO authenticated, service_role;

-- Schedule daily maintenance at 03:00 UTC if pg_cron is installed
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.unschedule(jobid)
    FROM cron.job
    WHERE jobname = 'inv_intelligence_daily_maintenance';

    PERFORM cron.schedule(
      'inv_intelligence_daily_maintenance',
      '0 3 * * *',
      $cron$SELECT public.fn_run_scheduled_inventory_intelligence(NULL);$cron$
    );
  END IF;
END $$;

-- =============================================================================
-- 4. Autonomous Job Queue RPCs (fn_enqueue_autonomous_job & fn_claim_next_autonomous_job)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_enqueue_autonomous_job(
  p_company_id uuid,
  p_job_type text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_claims          text;
  v_is_service_role boolean := false;
  v_auth_uid        uuid := auth.uid();
  v_role            text;
  v_job_id          uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  v_claims := current_setting('request.jwt.claims', true);
  IF current_user IN ('postgres', 'service_role', 'supabase_admin')
     OR (v_claims IS NOT NULL AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
  THEN
    v_is_service_role := true;
  END IF;

  IF NOT v_is_service_role AND NOT public.is_super_admin() THEN
    SELECT lower(ucr.role) INTO v_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_auth_uid AND ucr.company_id = p_company_id
    LIMIT 1;
    IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'manager', 'branch_manager', 'procurement', 'inventory_manager') THEN
      RAISE EXCEPTION 'access_denied: صلاحيتك (%) لا تسمح بجدولة مهام الذكاء الخلفية', COALESCE(v_role, 'none');
    END IF;
  END IF;

  IF p_job_type NOT IN ('full_orchestration', 'outcome_verification', 'snapshot_refresh') THEN
    RAISE EXCEPTION 'نوع المهمة غير صالح: %', p_job_type;
  END IF;

  IF p_idempotency_key IS NULL OR trim(p_idempotency_key) = '' THEN
    RAISE EXCEPTION 'مفتاح عدم التكرار مطلوب';
  END IF;

  INSERT INTO public.inv_autonomous_jobs (company_id, job_type, status, idempotency_key)
  VALUES (p_company_id, p_job_type, 'queued', trim(p_idempotency_key))
  ON CONFLICT (company_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_job_id;

  IF v_job_id IS NULL THEN
    SELECT id INTO v_job_id
    FROM public.inv_autonomous_jobs
    WHERE company_id = p_company_id AND idempotency_key = trim(p_idempotency_key)
    LIMIT 1;
    RETURN jsonb_build_object('queued', true, 'idempotent', true, 'job_id', v_job_id);
  END IF;

  RETURN jsonb_build_object('queued', true, 'idempotent', false, 'job_id', v_job_id);
END;
$$;

REVOKE ALL ON FUNCTION public.fn_enqueue_autonomous_job(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_enqueue_autonomous_job(uuid, text, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.fn_claim_next_autonomous_job(
  p_worker_id text,
  p_lock_timeout_seconds integer DEFAULT 120
)
RETURNS public.inv_autonomous_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_claims text;
  v_job    public.inv_autonomous_jobs;
BEGIN
  v_claims := current_setting('request.jwt.claims', true);
  IF NOT (
    current_user IN ('postgres', 'service_role', 'supabase_admin')
    OR (v_claims IS NOT NULL AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
  ) THEN
    RAISE EXCEPTION 'access_denied: only trusted service_role worker may claim autonomous jobs';
  END IF;

  IF p_worker_id IS NULL OR trim(p_worker_id) = '' THEN
    RAISE EXCEPTION 'worker_id is required';
  END IF;

  UPDATE public.inv_autonomous_jobs
  SET
    status = CASE WHEN attempts < max_attempts THEN 'retrying' ELSE 'failed' END,
    error_message = COALESCE(error_message, 'Worker lock timeout exceeded'),
    locked_by = NULL,
    locked_at = NULL,
    next_retry_at = now() + interval '1 minute'
  WHERE status = 'running'
    AND timeout_at IS NOT NULL
    AND timeout_at < now();

  SELECT * INTO v_job
  FROM public.inv_autonomous_jobs
  WHERE status IN ('queued', 'retrying')
    AND COALESCE(next_retry_at, now()) <= now()
    AND attempts < max_attempts
  ORDER BY created_at ASC
  FOR UPDATE SKIP LOCKED
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  UPDATE public.inv_autonomous_jobs
  SET
    status = 'running',
    attempts = attempts + 1,
    locked_by = p_worker_id,
    locked_at = now(),
    timeout_at = now() + make_interval(secs => GREATEST(30, p_lock_timeout_seconds))
  WHERE id = v_job.id
  RETURNING * INTO v_job;

  RETURN v_job;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_claim_next_autonomous_job(text, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_claim_next_autonomous_job(text, integer) TO service_role;

-- =============================================================================
-- 5. State-Machine Hardened fn_transition_intelligence_decision
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_transition_intelligence_decision(
  p_company_id uuid,
  p_recommendation_id uuid,
  p_to_state text,
  p_reason text DEFAULT NULL,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_claims          text;
  v_is_service_role boolean := false;
  v_auth_uid        uuid := auth.uid();
  v_role            text;
  v_rec             public.inv_intelligence_recommendations;
  v_next_status     text;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  v_claims := current_setting('request.jwt.claims', true);
  IF current_user IN ('postgres', 'service_role', 'supabase_admin')
     OR (v_claims IS NOT NULL AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
  THEN
    v_is_service_role := true;
  END IF;

  IF NOT v_is_service_role AND NOT public.is_super_admin() THEN
    SELECT lower(ucr.role) INTO v_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_auth_uid AND ucr.company_id = p_company_id
    LIMIT 1;
    IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement') THEN
      RAISE EXCEPTION 'access_denied: صلاحيتك (%) لا تسمح بتغيير حالة التوصية', COALESCE(v_role, 'none');
    END IF;
  END IF;

  IF p_to_state NOT IN (
    'detected', 'analyzed', 'recommended', 'awaiting_approval',
    'approved', 'executed', 'verified', 'closed',
    'rejected', 'postponed', 'cancelled', 'failed', 'retrying'
  ) THEN
    RAISE EXCEPTION 'حالة غير صالحة: %', p_to_state;
  END IF;

  SELECT * INTO v_rec
  FROM public.inv_intelligence_recommendations
  WHERE id = p_recommendation_id AND company_id = p_company_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Recommendation not found for company';
  END IF;

  -- Enforce terminal state guards
  IF v_rec.lifecycle_state IN ('closed', 'cancelled') AND p_to_state <> v_rec.lifecycle_state THEN
    RAISE EXCEPTION 'لا يمكن تغيير حالة توصية مغلقة أو ملغاة (%)', v_rec.lifecycle_state;
  END IF;
  IF v_rec.lifecycle_state IN ('executed', 'verified') AND p_to_state IN ('detected', 'analyzed', 'recommended', 'awaiting_approval', 'approved', 'postponed', 'rejected') THEN
    RAISE EXCEPTION 'لا يمكن إعادة توصية منفّذة/مُتحقق منها (%) إلى الحالة (%)', v_rec.lifecycle_state, p_to_state;
  END IF;

  v_next_status := CASE p_to_state
    WHEN 'approved' THEN 'approved'
    WHEN 'executed' THEN 'executed'
    WHEN 'verified' THEN 'executed'
    WHEN 'closed' THEN 'executed'
    WHEN 'rejected' THEN 'rejected'
    WHEN 'postponed' THEN 'postponed'
    WHEN 'cancelled' THEN 'rejected'
    WHEN 'failed' THEN 'rejected'
    ELSE v_rec.status
  END;

  UPDATE public.inv_intelligence_recommendations
  SET
    lifecycle_state = p_to_state,
    status = v_next_status,
    decided_at = CASE WHEN p_to_state IN ('approved', 'rejected', 'postponed') THEN COALESCE(decided_at, now()) ELSE decided_at END,
    decided_by = CASE WHEN p_to_state IN ('approved', 'rejected', 'postponed') THEN COALESCE(decided_by, v_auth_uid) ELSE decided_by END,
    outcome_verified_at = CASE WHEN p_to_state IN ('verified', 'failed', 'closed') THEN COALESCE(outcome_verified_at, now()) ELSE outcome_verified_at END,
    outcome_notes = CASE WHEN p_to_state IN ('verified', 'closed', 'failed') THEN COALESCE(p_reason, outcome_notes) ELSE outcome_notes END,
    updated_at = now()
  WHERE id = p_recommendation_id AND company_id = p_company_id;

  INSERT INTO public.inv_decision_audit_trail (
    company_id, recommendation_id, from_state, to_state, actor_id, reason, metadata
  ) VALUES (
    p_company_id, p_recommendation_id, v_rec.lifecycle_state, p_to_state, v_auth_uid, p_reason, COALESCE(p_metadata, '{}'::jsonb)
  );

  RETURN jsonb_build_object(
    'recommendation_id', p_recommendation_id,
    'from_state', v_rec.lifecycle_state,
    'to_state', p_to_state,
    'status', v_next_status
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_transition_intelligence_decision(uuid, uuid, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_transition_intelligence_decision(uuid, uuid, text, text, jsonb) TO authenticated, service_role;

-- =============================================================================
-- 6. Hardened fn_create_ai_purchase_order_atomic (Base-Currency Gate + Lock)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_create_ai_purchase_order_atomic(
  p_company_id uuid,
  p_supplier_id uuid,
  p_buyer_id uuid,
  p_product_id uuid,
  p_product_name text,
  p_quantity integer,
  p_unit_cost numeric,
  p_reason text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_claims            text;
  v_is_service_role   boolean := false;
  v_auth_uid          uuid := auth.uid();
  v_actor_id          uuid;
  v_role              text;
  v_resolved_supplier uuid;
  v_supplier_currency text;
  v_supplier_status   text;
  v_supplier_approved boolean;
  v_base_currency     text := 'SAR';
  v_fx_rate           numeric := 1;
  v_total_base        numeric;
  v_product_name      text;
  v_uom               text;
  v_unit_price        numeric;
  v_net_unit_price    numeric;
  v_subtotal          numeric;
  v_tax_amount        numeric;
  v_total             numeric;
  v_payload_hash      text;
  v_po_id             uuid;
  v_existing_hash     text;
  v_po_number         text;
  v_existing_total    numeric;
  v_existing_currency text;
  v_existing_supplier uuid;
  v_neg_stock         numeric;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  v_claims := current_setting('request.jwt.claims', true);
  IF current_user IN ('postgres', 'service_role', 'supabase_admin')
     OR (v_claims IS NOT NULL AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
  THEN
    v_is_service_role := true;
  END IF;

  IF NOT v_is_service_role THEN
    IF v_auth_uid IS NULL THEN
      RAISE EXCEPTION 'access_denied: المستخدم غير مصادق عليه';
    END IF;
    IF p_buyer_id IS NOT NULL AND p_buyer_id <> v_auth_uid THEN
      RAISE EXCEPTION 'access_denied: لا يمكن انتحال هوية المشتري (buyer_id mismatch)';
    END IF;
    v_actor_id := v_auth_uid;

    IF NOT public.is_super_admin() THEN
      SELECT lower(ucr.role) INTO v_role
      FROM public.user_company_roles ucr
      WHERE ucr.user_id = v_auth_uid AND ucr.company_id = p_company_id
      LIMIT 1;
      IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'manager', 'branch_manager', 'accountant', 'procurement') THEN
        RAISE EXCEPTION 'access_denied: صلاحيتك (%) لا تسمح بإنشاء أوامر الشراء', COALESCE(v_role, 'none');
      END IF;
    END IF;
  ELSE
    v_actor_id := COALESCE(p_buyer_id, v_auth_uid);
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'buyer_id مطلوب عند التنفيذ عبر service_role';
    END IF;
  END IF;

  IF p_quantity IS NULL OR p_quantity <= 0 THEN
    RAISE EXCEPTION 'الكمية يجب أن تكون موجبة (quantity > 0)';
  END IF;
  IF p_unit_cost IS NULL OR p_unit_cost <= 0 THEN
    RAISE EXCEPTION 'سعر الوحدة الموثوق مطلوب لإنشاء أمر الشراء ولا يُسمح بالسعر الصفري (unit_cost > 0)';
  END IF;
  IF p_idempotency_key IS NULL OR trim(p_idempotency_key) = '' THEN
    RAISE EXCEPTION 'مفتاح الأمان (idempotency_key) مطلوب ولا يجوز أن يكون فارغاً';
  END IF;
  IF p_product_id IS NULL THEN
    RAISE EXCEPTION 'معرف الصنف (product_id) مطلوب';
  END IF;
  IF p_supplier_id IS NULL THEN
    RAISE EXCEPTION 'معرف المورد (supplier_id) مطلوب';
  END IF;

  -- Server-side negative stock audit veto
  SELECT MIN(ps.quantity) INTO v_neg_stock
  FROM public.product_stock ps
  WHERE ps.company_id = p_company_id AND ps.product_id = p_product_id AND ps.quantity < 0;
  IF v_neg_stock IS NOT NULL THEN
    RAISE EXCEPTION 'حجب تدقيقي: يوجد رصيد مخزني سالب (%) لهذا الصنف — يجب الجرد والتسوية قبل إصدار أمر شراء', v_neg_stock;
  END IF;

  -- Strictly require active & not-unapproved supplier
  SELECT ps.supplier_id, COALESCE(ps.currency, 'SAR'), ps.status, ps.is_approved
  INTO v_resolved_supplier, v_supplier_currency, v_supplier_status, v_supplier_approved
  FROM public.prc_suppliers ps
  WHERE ps.company_id = p_company_id
    AND (ps.supplier_id = p_supplier_id OR ps.party_id = p_supplier_id)
  ORDER BY (ps.supplier_id = p_supplier_id) DESC
  LIMIT 1;

  IF v_resolved_supplier IS NULL THEN
    RAISE EXCEPTION 'المورد غير مسجل في وحدة المشتريات (prc_suppliers) لهذه الشركة';
  END IF;
  IF v_supplier_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'المورد غير مؤهل لإصدار أمر شراء (حالة المورد: %)', COALESCE(v_supplier_status, 'NULL');
  END IF;
  IF v_supplier_approved IS FALSE THEN
    RAISE EXCEPTION 'المورد غير معتمد لإصدار أوامر الشراء (is_approved = false)';
  END IF;

  SELECT p.name_ar, NULLIF(trim(p.unit), '')
  INTO v_product_name, v_uom
  FROM public.products p
  WHERE p.id = p_product_id AND p.company_id = p_company_id AND p.deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'الصنف غير موجود أو محذوف في هذه الشركة';
  END IF;

  IF v_uom IS NULL THEN
    SELECT NULLIF(trim(pu.uom_name), '') INTO v_uom
    FROM public.product_uoms pu
    WHERE pu.product_id = p_product_id
    ORDER BY (pu.conversion_factor = 1) DESC, pu.conversion_factor ASC
    LIMIT 1;
  END IF;
  v_uom := COALESCE(v_uom, 'قطعة');

  v_unit_price     := ROUND(p_unit_cost, 4);
  v_net_unit_price := v_unit_price;
  v_subtotal       := ROUND(p_quantity::numeric * v_net_unit_price, 4);
  v_tax_amount     := 0;
  v_total          := ROUND(v_subtotal + v_tax_amount, 4);

  -- Resolve company base currency & latest exchange rate for 5,000 gate
  SELECT COALESCE(NULLIF(trim(c.base_currency), ''), 'SAR')
  INTO v_base_currency
  FROM public.companies c WHERE c.id = p_company_id;

  IF upper(v_supplier_currency) <> upper(v_base_currency) THEN
    SELECT er.rate_to_base INTO v_fx_rate
    FROM public.exchange_rates er
    WHERE er.company_id = p_company_id AND upper(er.currency_code) = upper(v_supplier_currency)
    ORDER BY er.effective_date DESC, er.created_at DESC
    LIMIT 1;
    v_fx_rate := COALESCE(v_fx_rate, 1);
  END IF;

  v_total_base := public.fn_to_base_amount(v_supplier_currency, v_total, v_fx_rate, v_base_currency);

  IF NOT v_is_service_role AND NOT public.is_super_admin() THEN
    IF v_total_base >= 5000 AND v_role NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'access_denied: أوامر الشراء بقيمة 5,000 % فأكثر (المعادل: %) تتطلب اعتماد المالك أو المدير العام (Owner/Admin)', v_base_currency, ROUND(v_total_base, 2);
    END IF;
  END IF;

  v_payload_hash := md5(
    p_company_id::text || '|' ||
    v_resolved_supplier::text || '|' ||
    p_product_id::text || '|' ||
    p_quantity::text || '|' ||
    v_unit_price::text || '|' ||
    v_supplier_currency::text
  );

  -- Advisory lock eliminates concurrent 23505 race on first insert
  PERFORM pg_advisory_xact_lock(hashtext('ai_po:' || p_company_id::text || ':' || p_idempotency_key));

  SELECT po.po_id, po.idempotency_payload_hash, po.po_number, po.total_amount, po.currency, po.supplier_id
  INTO v_po_id, v_existing_hash, v_po_number, v_existing_total, v_existing_currency, v_existing_supplier
  FROM public.prc_purchase_orders po
  WHERE po.company_id = p_company_id AND po.idempotency_key = p_idempotency_key
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing_hash IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION 'idempotency_conflict: تم استخدام مفتاح الأمان (%) مسبقاً بمعاملات مختلفة', p_idempotency_key;
    END IF;

    RETURN jsonb_build_object(
      'po_id',                v_po_id,
      'idempotent',           true,
      'po_number',            v_po_number,
      'resolved_supplier_id', v_existing_supplier,
      'unit_of_measure',      v_uom,
      'currency',             v_existing_currency,
      'total',                v_existing_total,
      'message',              'تم إرجاع أمر الشراء الحالي (طلب مكرر محمي بمفتاح الأمان)'
    );
  END IF;

  v_po_number := 'PO-AI-' || to_char(now(), 'YYYYMMDD-HH24MISS') || '-'
                           || substr(md5(p_idempotency_key || now()::text), 1, 6);

  INSERT INTO public.prc_purchase_orders (
    company_id, po_number, supplier_id, buyer_id, status, issue_date,
    currency, subtotal, tax_amount, total_amount, notes,
    idempotency_key, idempotency_payload_hash
  )
  VALUES (
    p_company_id, v_po_number, v_resolved_supplier, v_actor_id, 'draft', CURRENT_DATE,
    v_supplier_currency, v_subtotal, v_tax_amount, v_total,
    'توصية ذكاء المخزون [' || p_idempotency_key || ']: ' || coalesce(p_reason, ''),
    p_idempotency_key, v_payload_hash
  )
  RETURNING po_id INTO v_po_id;

  INSERT INTO public.prc_purchase_order_items (
    po_id, company_id, product_id, description, quantity,
    unit_of_measure, unit_price, discount_percentage,
    net_unit_price, tax_percentage, total_price
  )
  VALUES (
    v_po_id, p_company_id, p_product_id,
    coalesce(NULLIF(trim(p_product_name), ''), v_product_name, 'صنف موصى بشرائه (ذكاء المخزون)'),
    p_quantity, v_uom, v_unit_price, 0.00, v_net_unit_price, 0.00, v_total
  );

  RETURN jsonb_build_object(
    'po_id',                v_po_id,
    'idempotent',           false,
    'po_number',            v_po_number,
    'resolved_supplier_id', v_resolved_supplier,
    'unit_of_measure',      v_uom,
    'currency',             v_supplier_currency,
    'total',                v_total
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_create_ai_purchase_order_atomic(
  uuid, uuid, uuid, uuid, text, integer, numeric, text, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_create_ai_purchase_order_atomic(
  uuid, uuid, uuid, uuid, text, integer, numeric, text, text
) TO authenticated, service_role;

-- =============================================================================
-- 7. NEW Atomic Stock Transfer Execution RPC (with p_idempotency_key)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_execute_ai_stock_transfer_atomic(
  p_company_id uuid,
  p_product_id uuid,
  p_from_branch_id uuid,
  p_to_branch_id uuid,
  p_quantity numeric,
  p_recommended_qty numeric,
  p_urgency text,
  p_confidence_score numeric,
  p_reason text,
  p_decision_reason text,
  p_calculation_breakdown jsonb,
  p_source_snapshot jsonb,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_auth_uid      uuid := auth.uid();
  v_role          text;
  v_from_wh       uuid;
  v_to_wh         uuid;
  v_avail_stock   numeric;
  v_neg_stock     numeric;
  v_transfer_res  jsonb;
  v_transfer_id   uuid;
  v_rec_id        uuid;
  v_existing_rec  public.inv_intelligence_recommendations;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF v_auth_uid IS NULL THEN
    RAISE EXCEPTION 'access_denied: المستخدم غير مصادق عليه';
  END IF;

  IF NOT public.is_super_admin() THEN
    SELECT lower(ucr.role) INTO v_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_auth_uid AND ucr.company_id = p_company_id
    LIMIT 1;
    IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'manager', 'branch_manager', 'inventory_manager') THEN
      RAISE EXCEPTION 'access_denied: صلاحيتك (%) لا تسمح باعتماد وتنفيذ التحويلات المخزنية', COALESCE(v_role, 'none');
    END IF;
  END IF;

  IF p_quantity IS NULL OR p_quantity <= 0 THEN
    RAISE EXCEPTION 'الكمية يجب أن تكون موجبة (quantity > 0)';
  END IF;
  IF p_from_branch_id IS NULL OR p_to_branch_id IS NULL OR p_from_branch_id = p_to_branch_id THEN
    RAISE EXCEPTION 'يجب تحديد فرع مصدر وفرع وجهة مختلفين لإتمام التحويل المخزني';
  END IF;
  IF p_idempotency_key IS NULL OR trim(p_idempotency_key) = '' THEN
    RAISE EXCEPTION 'مفتاح الأمان (idempotency_key) مطلوب';
  END IF;

  -- Advisory lock prevents concurrent duplicate transfers
  PERFORM pg_advisory_xact_lock(hashtext('ai_transfer:' || p_company_id::text || ':' || p_idempotency_key));

  SELECT * INTO v_existing_rec
  FROM public.inv_intelligence_recommendations
  WHERE company_id = p_company_id AND idempotency_key = trim(p_idempotency_key)
  LIMIT 1;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'recommendation_id', v_existing_rec.id,
      'transfer_id', v_existing_rec.linked_transfer_id,
      'idempotent', true,
      'status', v_existing_rec.status
    );
  END IF;

  -- Negative stock audit veto
  SELECT MIN(ps.quantity) INTO v_neg_stock
  FROM public.product_stock ps
  WHERE ps.company_id = p_company_id AND ps.product_id = p_product_id AND ps.quantity < 0;
  IF v_neg_stock IS NOT NULL THEN
    RAISE EXCEPTION 'حجب تدقيقي: يوجد رصيد مخزني سالب (%) لهذا الصنف — يجب الجرد والتسوية قبل التحويل', v_neg_stock;
  END IF;

  SELECT w.id INTO v_from_wh
  FROM public.warehouses w
  WHERE w.company_id = p_company_id AND w.branch_id = p_from_branch_id AND w.deleted_at IS NULL
  ORDER BY w.is_primary DESC, w.created_at ASC
  LIMIT 1;

  SELECT w.id INTO v_to_wh
  FROM public.warehouses w
  WHERE w.company_id = p_company_id AND w.branch_id = p_to_branch_id AND w.deleted_at IS NULL
  ORDER BY w.is_primary DESC, w.created_at ASC
  LIMIT 1;

  IF v_from_wh IS NULL OR v_to_wh IS NULL OR v_from_wh = v_to_wh THEN
    RAISE EXCEPTION 'تعذر تحديد مستودع المصدر أو الوجهة لإتمام التحويل المخزني';
  END IF;

  SELECT COALESCE(GREATEST(0, ps.quantity - COALESCE(ps.reserved_quantity, 0) - COALESCE(ps.damaged_quantity, 0)), 0)
  INTO v_avail_stock
  FROM public.product_stock ps
  WHERE ps.company_id = p_company_id AND ps.product_id = p_product_id AND ps.warehouse_id = v_from_wh
  FOR UPDATE;

  IF COALESCE(v_avail_stock, 0) < p_quantity THEN
    RAISE EXCEPTION 'الكمية المطلوبة (%) تتجاوز المتاح الفعلي في مستودع المصدر (%)', p_quantity, COALESCE(v_avail_stock, 0);
  END IF;

  v_transfer_res := public.create_stock_transfer(
    v_from_wh,
    v_to_wh,
    jsonb_build_array(jsonb_build_object('product_id', p_product_id, 'quantity', p_quantity)),
    p_company_id,
    v_auth_uid,
    'تحويل ذكاء المخزون [' || trim(p_idempotency_key) || ']: ' || COALESCE(p_reason, '')
  );

  v_transfer_id := NULLIF(v_transfer_res ->> 'transfer_id', '')::uuid;
  IF v_transfer_id IS NULL THEN
    RAISE EXCEPTION 'لم يرجع نظام المستودعات رقم سند التحويل';
  END IF;

  UPDATE public.stock_transfers
  SET idempotency_key = trim(p_idempotency_key)
  WHERE id = v_transfer_id AND company_id = p_company_id;

  INSERT INTO public.inv_intelligence_recommendations (
    company_id, rec_type, product_id, from_branch_id, to_branch_id,
    recommended_qty, approved_qty, urgency, confidence_score,
    reason, calculation_breakdown, source_snapshot,
    status, lifecycle_state, decision_reason, decided_by, decided_at,
    linked_transfer_id, idempotency_key, agent_id
  )
  VALUES (
    p_company_id, 'transfer', p_product_id, p_from_branch_id, p_to_branch_id,
    COALESCE(p_recommended_qty, p_quantity), p_quantity, COALESCE(p_urgency, 'medium'),
    COALESCE(p_confidence_score, 0), COALESCE(p_reason, ''),
    COALESCE(p_calculation_breakdown, '{}'::jsonb), COALESCE(p_source_snapshot, '{}'::jsonb),
    'executed', 'executed', p_decision_reason, v_auth_uid, now(),
    v_transfer_id, trim(p_idempotency_key), 'branch_transfer_optimization'
  )
  RETURNING id INTO v_rec_id;

  INSERT INTO public.inv_decision_audit_trail (
    company_id, recommendation_id, from_state, to_state, actor_id, reason, metadata
  )
  VALUES (
    p_company_id, v_rec_id, 'awaiting_approval', 'executed', v_auth_uid,
    COALESCE(p_decision_reason, p_reason),
    jsonb_build_object('transfer_id', v_transfer_id, 'from_warehouse_id', v_from_wh, 'to_warehouse_id', v_to_wh, 'qty', p_quantity)
  );

  RETURN jsonb_build_object(
    'recommendation_id', v_rec_id,
    'transfer_id', v_transfer_id,
    'idempotent', false,
    'status', 'executed'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_execute_ai_stock_transfer_atomic(
  uuid, uuid, uuid, uuid, numeric, numeric, text, numeric, text, text, jsonb, jsonb, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_execute_ai_stock_transfer_atomic(
  uuid, uuid, uuid, uuid, numeric, numeric, text, numeric, text, text, jsonb, jsonb, text
) TO authenticated, service_role;

-- =============================================================================
-- 8. Fix fn_get_inventory_intelligence_summary (Currency + LEFT JOIN Branch Fix)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_get_inventory_intelligence_summary(
  p_company_id uuid,
  p_lookback_days integer DEFAULT 365,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_main_branch_id    uuid;
  v_base_currency     text := 'SAR';
  v_days              integer := LEAST(GREATEST(COALESCE(p_lookback_days, 365), 30), 730);
  v_branches          jsonb;
  v_totals            jsonb;
  v_top_alerts        jsonb;
  v_open_pos          jsonb;
  v_pending_transfers jsonb;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT COALESCE(NULLIF(trim(c.base_currency), ''), 'SAR')
  INTO v_base_currency
  FROM public.companies c WHERE c.id = p_company_id;

  SELECT id INTO v_main_branch_id
  FROM public.branches
  WHERE company_id = p_company_id AND is_main = true
  LIMIT 1;

  SELECT COALESCE(jsonb_agg(b_row ORDER BY b_row.is_main DESC, b_row.name), '[]'::jsonb)
  INTO v_branches
  FROM (
    SELECT
      b.id, b.name, b.code, b.is_main,
      COALESCE((
        SELECT jsonb_agg(jsonb_build_object('id', w.id, 'name_ar', w.name_ar, 'is_primary', w.is_primary))
        FROM public.warehouses w
        WHERE w.company_id = p_company_id AND w.branch_id = b.id AND w.deleted_at IS NULL
      ), '[]'::jsonb) AS warehouses
    FROM public.branches b
    WHERE b.company_id = p_company_id
  ) b_row;

  WITH stock_by_prod AS (
    SELECT
      ps.product_id,
      SUM(COALESCE(ps.quantity, 0)) AS total_qty,
      SUM(GREATEST(COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)), 0)) AS avail_qty,
      SUM(GREATEST(COALESCE(ps.quantity, 0), 0) * COALESCE(NULLIF(ps.weighted_avg_cost, 0), p.cost_price, p.purchase_price, 0)) AS stock_cost
    FROM public.product_stock ps
    JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
    JOIN public.products p ON p.id = ps.product_id AND p.company_id = p_company_id AND p.deleted_at IS NULL
    WHERE ps.company_id = p_company_id
      AND (p_branch_id IS NULL OR w.branch_id = p_branch_id)
    GROUP BY ps.product_id
  ),
  sales_by_prod AS (
    SELECT
      ii.product_id,
      SUM(CASE WHEN i.type = 'sale' THEN ii.quantity ELSE -ii.quantity END) AS net_qty,
      SUM(
        CASE WHEN i.type = 'sale' THEN 1 ELSE -1 END
        * public.fn_to_base_amount(i.currency_code, ii.total, i.exchange_rate, v_base_currency)
      ) AS net_rev
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE i.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND i.type IN ('sale', 'sale_return', 'sales_return', 'return_sale')
      AND i.status IN ('posted', 'paid', 'partial', 'approved')
      AND i.issue_date >= (CURRENT_DATE - v_days)
      AND (p_branch_id IS NULL OR COALESCE(i.branch_id, v_main_branch_id) = p_branch_id)
    GROUP BY ii.product_id
  ),
  prod_summary AS (
    SELECT
      p.id,
      p.name_ar,
      p.sku,
      p.part_number,
      COALESCE(p.min_stock_level, 0) AS min_stock_level,
      COALESCE(sp.total_qty, 0) AS total_qty,
      COALESCE(sp.avail_qty, 0) AS avail_qty,
      COALESCE(sp.stock_cost, 0) AS stock_cost,
      COALESCE(sl.net_qty, 0) AS net_qty_lookback,
      COALESCE(sl.net_rev, 0) AS net_rev_lookback
    FROM public.products p
    LEFT JOIN stock_by_prod sp ON sp.product_id = p.id
    LEFT JOIN sales_by_prod sl ON sl.product_id = p.id
    WHERE p.company_id = p_company_id
      AND p.deleted_at IS NULL
      AND COALESCE(p.item_type, 'stock') <> 'service'
  )
  SELECT
    jsonb_build_object(
      'total_products', count(*),
      'in_stock_count', count(*) FILTER (WHERE avail_qty > 0),
      'out_of_stock_count', count(*) FILTER (WHERE avail_qty <= 0),
      'low_stock_count', count(*) FILTER (WHERE avail_qty > 0 AND min_stock_level > 0 AND avail_qty <= min_stock_level),
      'negative_stock_count', count(*) FILTER (WHERE total_qty < 0),
      'total_stock_cost', ROUND(COALESCE(SUM(stock_cost), 0), 2),
      'net_revenue_lookback', ROUND(COALESCE(SUM(net_rev_lookback), 0), 2),
      'active_sold_products', count(*) FILTER (WHERE net_qty_lookback > 0),
      'base_currency', v_base_currency
    ),
    COALESCE((
      SELECT jsonb_agg(row_to_json(a))
      FROM (
        SELECT
          ps.id AS product_id,
          ps.name_ar,
          ps.sku,
          ps.part_number,
          ps.avail_qty,
          ps.min_stock_level,
          ps.net_qty_lookback,
          ROUND(ps.net_rev_lookback, 2) AS net_rev_lookback
        FROM prod_summary ps
        WHERE ps.net_qty_lookback > 0
          AND (ps.avail_qty <= 0 OR (ps.min_stock_level > 0 AND ps.avail_qty <= ps.min_stock_level))
        ORDER BY ps.net_rev_lookback DESC, ps.net_qty_lookback DESC
        LIMIT 25
      ) a
    ), '[]'::jsonb)
  INTO v_totals, v_top_alerts
  FROM prod_summary;

  SELECT COALESCE(jsonb_agg(row_to_json(po_row)), '[]'::jsonb)
  INTO v_open_pos
  FROM (
    SELECT
      poi.product_id,
      SUM(GREATEST(poi.quantity - COALESCE(poi.received_quantity, 0), 0)) AS open_qty,
      MIN(po.expected_delivery_date) AS earliest_eta
    FROM public.prc_purchase_order_items poi
    JOIN public.prc_purchase_orders po ON po.po_id = poi.po_id
    WHERE po.company_id = p_company_id
      AND po.status IN ('draft', 'sent', 'approved', 'partially_received')
    GROUP BY poi.product_id
    HAVING SUM(GREATEST(poi.quantity - COALESCE(poi.received_quantity, 0), 0)) > 0
    ORDER BY MIN(po.expected_delivery_date) ASC NULLS LAST, SUM(GREATEST(poi.quantity - COALESCE(poi.received_quantity, 0), 0)) DESC
    LIMIT 200
  ) po_row;

  SELECT COALESCE(jsonb_agg(row_to_json(tr_row)), '[]'::jsonb)
  INTO v_pending_transfers
  FROM (
    SELECT
      sti.product_id,
      wf.branch_id AS from_branch_id,
      wt.branch_id AS to_branch_id,
      SUM(GREATEST(COALESCE(sti.quantity, 0), 0)) AS quantity
    FROM public.stock_transfer_items sti
    JOIN public.stock_transfers st ON st.id = sti.transfer_id
    JOIN public.warehouses wf ON wf.id = st.from_warehouse_id
    JOIN public.warehouses wt ON wt.id = st.to_warehouse_id
    WHERE st.company_id = p_company_id
      AND st.status = 'pending'
      AND (p_branch_id IS NULL OR wf.branch_id = p_branch_id OR wt.branch_id = p_branch_id)
    GROUP BY sti.product_id, wf.branch_id, wt.branch_id
    ORDER BY SUM(GREATEST(COALESCE(sti.quantity, 0), 0)) DESC
    LIMIT 200
  ) tr_row;

  RETURN jsonb_build_object(
    'generated_at', now(),
    'lookback_days', v_days,
    'branch_id', p_branch_id,
    'base_currency', v_base_currency,
    'branches', v_branches,
    'totals', v_totals,
    'top_alerts', v_top_alerts,
    'open_pos', v_open_pos,
    'pending_transfers', v_pending_transfers
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_get_inventory_intelligence_summary(uuid, integer, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_get_inventory_intelligence_summary(uuid, integer, uuid) TO authenticated, service_role;

-- =============================================================================
-- 9. Fix fn_get_inventory_intelligence_products_page (Currency + Branch + Escape)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_get_inventory_intelligence_products_page(
  p_company_id uuid,
  p_lookback_days integer DEFAULT 365,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_search text DEFAULT NULL::text,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_limit          integer := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200);
  v_offset         integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_days           integer := LEAST(GREATEST(COALESCE(p_lookback_days, 365), 30), 730);
  v_search         text := NULLIF(btrim(p_search), '');
  v_escaped_search text;
  v_main_branch_id uuid;
  v_base_currency  text := 'SAR';
  v_total          integer;
  v_items          jsonb;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  PERFORM public.fn_assert_company_access(p_company_id);

  IF v_search IS NOT NULL THEN
    v_escaped_search := replace(replace(replace(v_search, '\', '\\'), '%', '\%'), '_', '\_');
  END IF;

  SELECT COALESCE(NULLIF(trim(c.base_currency), ''), 'SAR')
  INTO v_base_currency
  FROM public.companies c WHERE c.id = p_company_id;

  SELECT id INTO v_main_branch_id
  FROM public.branches
  WHERE company_id = p_company_id AND is_main = true
  LIMIT 1;

  SELECT count(*)::integer INTO v_total
  FROM public.products p
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND COALESCE(p.item_type, 'stock') <> 'service'
    AND (
      v_escaped_search IS NULL
      OR p.name_ar ILIKE '%' || v_escaped_search || '%' ESCAPE '\'
      OR p.sku ILIKE '%' || v_escaped_search || '%' ESCAPE '\'
      OR p.part_number ILIKE '%' || v_escaped_search || '%' ESCAPE '\'
    );

  WITH page_prods AS (
    SELECT p.id, p.name_ar, p.sku, p.part_number, p.brand, p.size, p.min_stock_level,
           p.cost_price, p.purchase_price, p.sale_price, p.category_id, pc.name AS category_name
    FROM public.products p
    LEFT JOIN public.product_categories pc ON pc.id = p.category_id
    WHERE p.company_id = p_company_id
      AND p.deleted_at IS NULL
      AND COALESCE(p.item_type, 'stock') <> 'service'
      AND (
        v_escaped_search IS NULL
        OR p.name_ar ILIKE '%' || v_escaped_search || '%' ESCAPE '\'
        OR p.sku ILIKE '%' || v_escaped_search || '%' ESCAPE '\'
        OR p.part_number ILIKE '%' || v_escaped_search || '%' ESCAPE '\'
      )
    ORDER BY p.name_ar ASC, p.id ASC
    LIMIT v_limit OFFSET v_offset
  ),
  stock_agg AS (
    SELECT
      ps.product_id,
      SUM(COALESCE(ps.quantity, 0)) AS physical_qty,
      SUM(GREATEST(COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)), 0)) AS available_qty
    FROM public.product_stock ps
    JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
    WHERE ps.company_id = p_company_id
      AND ps.product_id IN (SELECT id FROM page_prods)
      AND (p_branch_id IS NULL OR w.branch_id = p_branch_id)
    GROUP BY ps.product_id
  ),
  sales_agg AS (
    SELECT
      ii.product_id,
      SUM(CASE WHEN i.type = 'sale' THEN ii.quantity ELSE -ii.quantity END) AS net_qty_lookback,
      SUM(
        CASE WHEN i.type = 'sale' THEN 1 ELSE -1 END
        * public.fn_to_base_amount(i.currency_code, ii.total, i.exchange_rate, v_base_currency)
      ) AS net_revenue_lookback
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE i.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND ii.product_id IN (SELECT id FROM page_prods)
      AND i.deleted_at IS NULL
      AND i.type IN ('sale', 'sale_return', 'sales_return', 'return_sale')
      AND i.status IN ('posted', 'paid', 'partial', 'approved')
      AND i.issue_date >= (CURRENT_DATE - v_days)
      AND (p_branch_id IS NULL OR COALESCE(i.branch_id, v_main_branch_id) = p_branch_id)
    GROUP BY ii.product_id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', pp.id,
    'name_ar', pp.name_ar,
    'sku', pp.sku,
    'part_number', pp.part_number,
    'brand', pp.brand,
    'size', pp.size,
    'category_name', pp.category_name,
    'min_stock_level', COALESCE(pp.min_stock_level, 0),
    'cost_price', COALESCE(pp.cost_price, pp.purchase_price, 0),
    'sale_price', COALESCE(pp.sale_price, 0),
    'physical_qty', COALESCE(sa.physical_qty, 0),
    'available_qty', COALESCE(sa.available_qty, 0),
    'net_qty_lookback', COALESCE(sl.net_qty_lookback, 0),
    'net_revenue_lookback', ROUND(COALESCE(sl.net_revenue_lookback, 0), 2)
  ) ORDER BY pp.name_ar ASC, pp.id ASC), '[]'::jsonb)
  INTO v_items
  FROM page_prods pp
  LEFT JOIN stock_agg sa ON sa.product_id = pp.id
  LEFT JOIN sales_agg sl ON sl.product_id = pp.id;

  RETURN jsonb_build_object(
    'total', v_total,
    'limit', v_limit,
    'offset', v_offset,
    'base_currency', v_base_currency,
    'items', v_items
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_get_inventory_intelligence_products_page(uuid, integer, uuid, text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_get_inventory_intelligence_products_page(uuid, integer, uuid, text, integer, integer) TO authenticated, service_role;

-- =============================================================================
-- 10. Consolidate fn_get_inventory_intelligence_snapshot
--     (Fast inline SQL + fn_to_base_amount + size + customer_demand + prc_supplier_id)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.fn_get_inventory_intelligence_snapshot(
  p_company_id uuid,
  p_lookback_days integer DEFAULT 365
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_main_branch_id       uuid;
  v_auth_branch          uuid;
  v_base_currency        text := 'SAR';
  v_days                 integer := LEAST(GREATEST(COALESCE(p_lookback_days, 365), 30), 730);
  v_branches             jsonb;
  v_products             jsonb;
  v_sales_history        jsonb;
  v_monthly_sales        jsonb;
  v_supplier_history     jsonb;
  v_open_pos             jsonb;
  v_pending_transfers    jsonb;
  v_fitments             jsonb;
  v_cross_refs           jsonb;
  v_stock_movements      jsonb;
  v_supplier_constraints jsonb;
  v_customer_demand      jsonb;
  v_sold_ids             uuid[];
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_auth_branch := public.fn_resolve_authorized_branch(p_company_id, NULL);

  SELECT COALESCE(NULLIF(trim(c.base_currency), ''), 'SAR')
  INTO v_base_currency
  FROM public.companies c WHERE c.id = p_company_id;

  SELECT id INTO v_main_branch_id
  FROM public.branches
  WHERE company_id = p_company_id AND is_main = true
  LIMIT 1;

  -- Branches & warehouses
  SELECT COALESCE(jsonb_agg(b_row ORDER BY b_row.is_main DESC, b_row.name), '[]'::jsonb) INTO v_branches
  FROM (
    SELECT b.id, b.name, b.code, b.is_main,
      COALESCE((
        SELECT jsonb_agg(jsonb_build_object('id', w.id, 'name_ar', w.name_ar, 'is_primary', w.is_primary))
        FROM public.warehouses w
        WHERE w.company_id = p_company_id AND w.branch_id = b.id AND w.deleted_at IS NULL
      ), '[]'::jsonb) AS warehouses
    FROM public.branches b
    WHERE b.company_id = p_company_id
  ) b_row;

  -- Sales history, monthly sales, and customer demand in a single pass with base-currency normalization
  WITH scoped_sales AS (
    SELECT
      ii.product_id,
      COALESCE(i.branch_id, v_main_branch_id) AS branch_id,
      i.party_id,
      i.issue_date,
      i.id AS invoice_id,
      CASE WHEN i.type = 'sale' THEN ii.quantity ELSE -ii.quantity END AS signed_qty,
      CASE WHEN i.type = 'sale' THEN 1 ELSE -1 END
        * public.fn_to_base_amount(i.currency_code, ii.total, i.exchange_rate, v_base_currency) AS signed_rev,
      CASE WHEN i.type = 'sale' THEN 1 ELSE -1 END
        * public.fn_effective_line_cogs_base(
            i.currency_code, i.exchange_rate, ii.quantity, ii.total,
            ii.cost_price, p.cost_price, p.purchase_price
          ) AS signed_cogs
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    JOIN public.products p ON p.id = ii.product_id
    WHERE i.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND i.type IN ('sale', 'sale_return', 'sales_return', 'return_sale')
      AND i.status IN ('posted', 'paid', 'partial', 'approved')
      AND i.issue_date >= (CURRENT_DATE - v_days)
      AND (v_auth_branch IS NULL OR COALESCE(i.branch_id, v_main_branch_id) = v_auth_branch)
  ),
  agg_sales AS (
    SELECT
      product_id,
      branch_id,
      SUM(CASE WHEN issue_date >= CURRENT_DATE - 30 THEN signed_qty ELSE 0 END) AS qty_30,
      SUM(CASE WHEN issue_date >= CURRENT_DATE - 90 THEN signed_qty ELSE 0 END) AS qty_90,
      SUM(CASE WHEN issue_date >= CURRENT_DATE - 180 THEN signed_qty ELSE 0 END) AS qty_180,
      SUM(signed_qty) AS qty_365,
      SUM(signed_rev) AS net_revenue_365,
      SUM(signed_cogs) AS net_cogs_365,
      COUNT(DISTINCT invoice_id) AS tx_count_365,
      MAX(issue_date) AS last_sale_date,
      MIN(issue_date) AS first_sale_date
    FROM scoped_sales
    GROUP BY product_id, branch_id
  ),
  agg_monthly AS (
    SELECT
      product_id,
      branch_id,
      to_char(date_trunc('month', issue_date), 'YYYY-MM') AS month_key,
      SUM(signed_qty) AS net_qty,
      SUM(signed_rev) AS net_revenue
    FROM scoped_sales
    GROUP BY product_id, branch_id, to_char(date_trunc('month', issue_date), 'YYYY-MM')
  ),
  agg_customer AS (
    SELECT
      ss.product_id,
      ss.party_id AS customer_id,
      COALESCE(pt.name, 'عميل نقدي') AS customer_name,
      SUM(ss.signed_qty) AS qty_365d,
      ROUND(SUM(ss.signed_rev), 2) AS revenue_365d,
      COUNT(DISTINCT ss.invoice_id) AS order_count,
      MAX(ss.issue_date) AS last_order_date
    FROM scoped_sales ss
    LEFT JOIN public.parties pt ON pt.id = ss.party_id
    WHERE ss.party_id IS NOT NULL
    GROUP BY ss.product_id, ss.party_id, pt.name
    HAVING SUM(ss.signed_qty) > 0
  )
  SELECT
    COALESCE((SELECT jsonb_agg(row_to_json(a)) FROM agg_sales a), '[]'::jsonb),
    COALESCE((SELECT jsonb_agg(row_to_json(m)) FROM agg_monthly m), '[]'::jsonb),
    COALESCE((SELECT jsonb_agg(row_to_json(cd)) FROM agg_customer cd), '[]'::jsonb),
    COALESCE((SELECT array_agg(DISTINCT product_id) FROM agg_sales), ARRAY[]::uuid[])
  INTO v_sales_history, v_monthly_sales, v_customer_demand, v_sold_ids;

  -- Active products (with stock OR sales in lookback window) using pre-aggregated stock CTE (no correlated subquery!)
  WITH wh_stock AS (
    SELECT
      ps.product_id,
      jsonb_agg(jsonb_build_object(
        'warehouse_id', ps.warehouse_id,
        'warehouse_name', w.name_ar,
        'branch_id', COALESCE(w.branch_id, v_main_branch_id),
        'quantity', COALESCE(ps.quantity, 0),
        'reserved_quantity', GREATEST(0, COALESCE(ps.reserved_quantity, 0)),
        'damaged_quantity', GREATEST(0, COALESCE(ps.damaged_quantity, 0)),
        'weighted_avg_cost', COALESCE(ps.weighted_avg_cost, 0)
      )) AS stock_by_warehouse,
      BOOL_OR(COALESCE(ps.quantity, 0) <> 0) AS has_stock
    FROM public.product_stock ps
    JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
    WHERE ps.company_id = p_company_id
      AND (v_auth_branch IS NULL OR COALESCE(w.branch_id, v_main_branch_id) = v_auth_branch)
    GROUP BY ps.product_id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', p.id,
    'name_ar', p.name_ar,
    'sku', p.sku,
    'part_number', p.part_number,
    'brand', p.brand,
    'size', p.size,
    'unit', p.unit,
    'category_id', p.category_id,
    'category_name', pc.name,
    'min_stock_level', COALESCE(p.min_stock_level, 0),
    'cost_price', COALESCE(p.cost_price, 0),
    'purchase_price', COALESCE(p.purchase_price, 0),
    'sale_price', COALESCE(p.sale_price, 0),
    'created_at', p.created_at,
    'stock_by_warehouse', COALESCE(ws.stock_by_warehouse, '[]'::jsonb)
  )), '[]'::jsonb) INTO v_products
  FROM public.products p
  LEFT JOIN public.product_categories pc ON pc.id = p.category_id
  LEFT JOIN wh_stock ws ON ws.product_id = p.id
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND COALESCE(p.item_type, 'stock') <> 'service'
    AND (COALESCE(ws.has_stock, false) OR p.id = ANY(v_sold_ids));

  -- Supplier history bounded to 730 days, base-currency normalized, with prc_supplier_id resolution
  WITH po_lead AS (
    SELECT
      poi.product_id,
      po.supplier_id AS prc_supplier_id,
      ps.party_id,
      AVG(GREATEST(1, (grn.receipt_date::date - po.issue_date::date)))::numeric(10,2) AS avg_lead_days,
      CASE WHEN SUM(poi.quantity) > 0
        THEN ROUND((SUM(LEAST(COALESCE(poi.received_quantity, 0), poi.quantity)) / SUM(poi.quantity)) * 100, 1)
        ELSE NULL
      END AS fulfillment_rate_pct
    FROM public.prc_purchase_order_items poi
    JOIN public.prc_purchase_orders po ON po.po_id = poi.po_id
    LEFT JOIN public.prc_suppliers ps ON ps.supplier_id = po.supplier_id AND ps.company_id = p_company_id
    LEFT JOIN public.prc_goods_receipts grn ON grn.po_id = po.po_id AND grn.company_id = p_company_id
    WHERE po.company_id = p_company_id
      AND po.issue_date >= (CURRENT_DATE - 730)
    GROUP BY poi.product_id, po.supplier_id, ps.party_id
  )
  SELECT COALESCE(jsonb_agg(row_to_json(sh)), '[]'::jsonb) INTO v_supplier_history
  FROM (
    SELECT
      ii.product_id,
      COALESCE(ps.supplier_id, i.party_id) AS supplier_id,
      ps.supplier_id AS prc_supplier_id,
      i.party_id AS party_id,
      (ps.supplier_id IS NOT NULL AND ps.status = 'active') AS is_procurement_registered,
      COALESCE(ps.trade_name, ps.legal_name, pt.name, 'مورد') AS supplier_name,
      v_base_currency AS currency,
      COUNT(DISTINCT i.id) AS order_count,
      SUM(ii.quantity) AS total_purchased_qty,
      ROUND(AVG(public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, v_base_currency)), 4) AS avg_unit_price,
      ROUND((ARRAY_AGG(public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, v_base_currency) ORDER BY i.issue_date DESC, i.created_at DESC))[1], 4) AS last_unit_price,
      MAX(i.issue_date) AS last_purchase_date,
      MAX(pl.avg_lead_days) AS avg_lead_days,
      MAX(pl.fulfillment_rate_pct) AS fulfillment_rate_pct
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.parties pt ON pt.id = i.party_id
    LEFT JOIN public.prc_suppliers ps ON ps.company_id = p_company_id AND ps.party_id = i.party_id
    LEFT JOIN po_lead pl ON pl.product_id = ii.product_id
      AND (pl.prc_supplier_id = ps.supplier_id OR pl.party_id = i.party_id)
    WHERE i.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND i.type = 'purchase'
      AND i.status IN ('posted', 'paid', 'partial', 'approved')
      AND i.party_id IS NOT NULL
      AND i.issue_date >= (CURRENT_DATE - 730)
    GROUP BY ii.product_id, ps.supplier_id, ps.status, ps.trade_name, ps.legal_name, i.party_id, pt.name
  ) sh;

  -- Open purchase orders
  SELECT COALESCE(jsonb_agg(row_to_json(op)), '[]'::jsonb) INTO v_open_pos
  FROM (
    SELECT
      poi.product_id,
      SUM(GREATEST(poi.quantity - COALESCE(poi.received_quantity, 0), 0)) AS open_qty,
      MIN(po.expected_delivery_date) AS earliest_eta
    FROM public.prc_purchase_order_items poi
    JOIN public.prc_purchase_orders po ON po.po_id = poi.po_id
    WHERE po.company_id = p_company_id
      AND po.status IN ('draft', 'sent', 'approved', 'partially_received')
    GROUP BY poi.product_id
    HAVING SUM(GREATEST(poi.quantity - COALESCE(poi.received_quantity, 0), 0)) > 0
  ) op;

  -- Pending transfers (strictly status = 'pending' and not reversed)
  SELECT COALESCE(jsonb_agg(row_to_json(pt_row)), '[]'::jsonb) INTO v_pending_transfers
  FROM (
    SELECT
      sti.product_id,
      wf.branch_id AS from_branch_id,
      wt.branch_id AS to_branch_id,
      SUM(GREATEST(COALESCE(sti.quantity, 0), 0)) AS quantity
    FROM public.stock_transfer_items sti
    JOIN public.stock_transfers st ON st.id = sti.transfer_id
    JOIN public.warehouses wf ON wf.id = st.from_warehouse_id
    JOIN public.warehouses wt ON wt.id = st.to_warehouse_id
    WHERE st.company_id = p_company_id
      AND st.status = 'pending'
      AND st.reversed_at IS NULL
    GROUP BY sti.product_id, wf.branch_id, wt.branch_id
  ) pt_row;

  -- Vehicle fitments
  SELECT COALESCE(jsonb_agg(row_to_json(f)), '[]'::jsonb) INTO v_fitments
  FROM (
    SELECT pf.product_id, v.make, v.model, v.year_start, v.year_end, v.engine
    FROM public.product_fitment pf
    JOIN public.vehicles v ON v.id = pf.vehicle_id AND v.deleted_at IS NULL
    WHERE pf.company_id = p_company_id AND pf.deleted_at IS NULL
  ) f;

  -- Cross references
  SELECT COALESCE(jsonb_agg(row_to_json(cr)), '[]'::jsonb) INTO v_cross_refs
  FROM (
    SELECT
      pcr.id, pcr.base_product_id, pcr.alternative_product_id,
      pcr.match_quality, pcr.relationship_type, pcr.status,
      pcr.confidence, pcr.source, pcr.notes
    FROM public.product_cross_references pcr
    WHERE pcr.company_id = p_company_id
  ) cr;

  -- Stock movements summary
  SELECT COALESCE(jsonb_agg(row_to_json(sm)), '[]'::jsonb) INTO v_stock_movements
  FROM (
    SELECT
      it.product_id,
      COALESCE(w.branch_id, v_main_branch_id) AS branch_id,
      MAX(CASE WHEN it.quantity > 0 THEN it.created_at END) AS last_receipt_at,
      COUNT(*) AS ledger_tx_count,
      COUNT(DISTINCT CASE WHEN it.quantity < 0 THEN it.created_at::date END) AS issue_days_count
    FROM public.inventory_transactions it
    JOIN public.warehouses w ON w.id = it.warehouse_id
    WHERE it.company_id = p_company_id
      AND it.deleted_at IS NULL
      AND it.created_at >= (now() - make_interval(days => v_days))
    GROUP BY it.product_id, COALESCE(w.branch_id, v_main_branch_id)
  ) sm;

  -- Supplier ordering constraints & verified base UOM
  SELECT COALESCE(jsonb_agg(row_to_json(sc)), '[]'::jsonb) INTO v_supplier_constraints
  FROM (
    SELECT
      sp.product_id,
      sp.supplier_id,
      ps.party_id,
      sp.minimum_order_quantity,
      sp.order_multiple,
      sp.lead_time_days,
      sp.default_currency,
      sp.preferred_supplier,
      COALESCE(NULLIF(trim(p.unit), ''), u.uom_name) AS uom_name,
      COALESCE(u.conversion_factor, 1) AS conversion_factor
    FROM public.prc_supplier_products sp
    JOIN public.prc_suppliers ps ON ps.supplier_id = sp.supplier_id AND ps.company_id = p_company_id
    JOIN public.products p ON p.id = sp.product_id AND p.company_id = p_company_id
    LEFT JOIN LATERAL (
      SELECT pu.uom_name, pu.conversion_factor
      FROM public.product_uoms pu
      WHERE pu.product_id = sp.product_id
      ORDER BY (pu.conversion_factor = 1) DESC, pu.conversion_factor ASC
      LIMIT 1
    ) u ON true
    WHERE sp.company_id = p_company_id
      AND sp.is_active = true
      AND ps.status = 'active'
  ) sc;

  RETURN jsonb_build_object(
    'generated_at', now(),
    'lookback_days', v_days,
    'base_currency', v_base_currency,
    'branches', v_branches,
    'products', v_products,
    'sales_history', v_sales_history,
    'monthly_sales', v_monthly_sales,
    'customer_demand', v_customer_demand,
    'supplier_history', v_supplier_history,
    'open_pos', v_open_pos,
    'pending_transfers', v_pending_transfers,
    'fitments', v_fitments,
    'cross_references', v_cross_refs,
    'stock_movements', v_stock_movements,
    'supplier_constraints', v_supplier_constraints
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fn_get_inventory_intelligence_snapshot(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_get_inventory_intelligence_snapshot(uuid, integer) TO authenticated, service_role;

-- =============================================================================
-- 11. Fix ai_inventory_intelligence (Status, Returns, Service, Available Stock)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.ai_inventory_intelligence(
  p_company_id uuid,
  p_days_lookback integer DEFAULT 90,
  p_limit integer DEFAULT 20
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_days integer := LEAST(GREATEST(COALESCE(p_days_lookback, 90), 7), 365);
  v_lim integer := LEAST(GREATEST(COALESCE(p_limit, 20), 1), 50);
  v_stockout jsonb;
  v_dead_stock jsonb;
  v_rebalance jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  WITH sales_vel AS (
    SELECT
      ii.product_id,
      SUM(CASE WHEN inv.type = 'sale' THEN ii.quantity ELSE -ii.quantity END) AS sold_qty
    FROM public.invoice_items ii
    JOIN public.invoices inv ON inv.id = ii.invoice_id
    WHERE inv.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND inv.deleted_at IS NULL
      AND inv.type IN ('sale', 'sale_return', 'sales_return', 'return_sale')
      AND inv.status IN ('posted', 'paid', 'partial', 'approved')
      AND inv.issue_date >= (CURRENT_DATE - v_days)
    GROUP BY ii.product_id
    HAVING SUM(CASE WHEN inv.type = 'sale' THEN ii.quantity ELSE -ii.quantity END) > 0
  ),
  stock_tot AS (
    SELECT
      ps.product_id,
      SUM(GREATEST(COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)), 0)) AS total_stock
    FROM public.product_stock ps
    JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
    WHERE ps.company_id = p_company_id
    GROUP BY ps.product_id
  )
  SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_stockout
  FROM (
    SELECT
      p.id AS product_id,
      p.name_ar,
      p.part_number,
      COALESCE(st.total_stock, 0) AS current_stock,
      ROUND((sv.sold_qty / v_days::numeric), 2) AS daily_velocity,
      ROUND(COALESCE(st.total_stock, 0) / NULLIF(sv.sold_qty / v_days::numeric, 0), 1) AS days_of_cover,
      CEIL((sv.sold_qty / v_days::numeric) * 30 - COALESCE(st.total_stock, 0)) AS suggested_reorder_qty
    FROM sales_vel sv
    JOIN public.products p ON p.id = sv.product_id AND p.company_id = p_company_id AND p.deleted_at IS NULL AND COALESCE(p.item_type, 'stock') <> 'service'
    LEFT JOIN stock_tot st ON st.product_id = p.id
    WHERE COALESCE(st.total_stock, 0) / NULLIF(sv.sold_qty / v_days::numeric, 0) < 14
    ORDER BY sv.sold_qty DESC
    LIMIT v_lim
  ) t;

  WITH recent_sold AS (
    SELECT DISTINCT ii.product_id
    FROM public.invoice_items ii
    JOIN public.invoices inv ON inv.id = ii.invoice_id
    WHERE inv.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND inv.deleted_at IS NULL
      AND inv.type = 'sale'
      AND inv.status IN ('posted', 'paid', 'partial', 'approved')
      AND inv.issue_date >= (CURRENT_DATE - v_days)
  ),
  stock_tot AS (
    SELECT
      ps.product_id,
      SUM(GREATEST(COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)), 0)) AS total_stock
    FROM public.product_stock ps
    JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
    WHERE ps.company_id = p_company_id
    GROUP BY ps.product_id
    HAVING SUM(GREATEST(COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)), 0)) > 0
  )
  SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_dead_stock
  FROM (
    SELECT
      p.id AS product_id,
      p.name_ar,
      p.part_number,
      st.total_stock AS current_stock,
      COALESCE(p.cost_price, p.purchase_price, 0) AS unit_cost,
      ROUND(st.total_stock * COALESCE(p.cost_price, p.purchase_price, 0), 2) AS tied_capital
    FROM stock_tot st
    JOIN public.products p ON p.id = st.product_id AND p.company_id = p_company_id AND p.deleted_at IS NULL AND COALESCE(p.item_type, 'stock') <> 'service'
    LEFT JOIN recent_sold rs ON rs.product_id = p.id
    WHERE rs.product_id IS NULL
    ORDER BY (st.total_stock * COALESCE(p.cost_price, p.purchase_price, 0)) DESC
    LIMIT v_lim
  ) t;

  WITH wh_stock AS (
    SELECT
      ps.product_id,
      ps.warehouse_id,
      w.name_ar AS warehouse_name,
      w.branch_id,
      COALESCE(b.name, w.name_ar) AS branch_name,
      GREATEST(COALESCE(ps.quantity, 0) - GREATEST(0, COALESCE(ps.reserved_quantity, 0)) - GREATEST(0, COALESCE(ps.damaged_quantity, 0)), 0) AS quantity
    FROM public.product_stock ps
    JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
    LEFT JOIN public.branches b ON b.id = w.branch_id
    WHERE ps.company_id = p_company_id
  ),
  branch_sales AS (
    SELECT ii.product_id, inv.branch_id, SUM(ii.quantity) AS sold_qty
    FROM public.invoice_items ii
    JOIN public.invoices inv ON inv.id = ii.invoice_id
    WHERE inv.company_id = p_company_id
      AND ii.company_id = p_company_id
      AND inv.deleted_at IS NULL
      AND inv.type = 'sale'
      AND inv.status IN ('posted', 'paid', 'partial', 'approved')
      AND inv.issue_date >= (CURRENT_DATE - v_days)
    GROUP BY ii.product_id, inv.branch_id
    HAVING SUM(ii.quantity) > 0
  )
  SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_rebalance
  FROM (
    SELECT
      p.id AS product_id,
      p.name_ar,
      p.part_number,
      src.warehouse_id AS from_warehouse_id,
      src.branch_name AS from_branch,
      src.quantity AS source_qty,
      dst.warehouse_id AS to_warehouse_id,
      dst.branch_name AS to_branch,
      dst.quantity AS target_qty,
      LEAST(FLOOR(src.quantity / 2), 5) AS suggested_transfer_qty
    FROM wh_stock src
    JOIN wh_stock dst
      ON dst.product_id = src.product_id
     AND dst.warehouse_id <> src.warehouse_id
    JOIN branch_sales bs
      ON bs.product_id = dst.product_id
     AND bs.branch_id = dst.branch_id
    JOIN public.products p ON p.id = src.product_id AND p.deleted_at IS NULL AND COALESCE(p.item_type, 'stock') <> 'service'
    WHERE src.quantity >= 6
      AND dst.quantity <= 1
    ORDER BY bs.sold_qty DESC, src.quantity DESC
    LIMIT v_lim
  ) t;

  RETURN jsonb_build_object(
    'lookback_days', v_days,
    'stockout_risk', v_stockout,
    'dead_stock', v_dead_stock,
    'branch_rebalancing', v_rebalance
  );
END;
$$;

REVOKE ALL ON FUNCTION public.ai_inventory_intelligence(uuid, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ai_inventory_intelligence(uuid, integer, integer) TO authenticated, service_role;
