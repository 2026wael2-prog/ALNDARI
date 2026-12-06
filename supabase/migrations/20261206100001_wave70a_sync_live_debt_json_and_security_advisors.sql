-- ============================================================================
-- Wave 70A: Sync Live Debt JSON RPC, Close All Supabase Security Advisor ERRORs
--           & WARNs, Fix RLS InitPlans, and Exclude Treasury/Inventory Accounts
--           from Canonical Party Balances (Preserving Al-Mizan MZ-* Party Accounts)
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

-- 1. Backport live `get_debt_followup_dashboard_json` into Git migrations & revoke anon
CREATE OR REPLACE FUNCTION public.get_debt_followup_dashboard_json(
  p_company_id uuid,
  p_due_soon_days integer DEFAULT 7,
  p_critical_days integer DEFAULT 30,
  p_reminder_window_days integer DEFAULT 3,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_limit integer DEFAULT 10000
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  SELECT COALESCE(
    jsonb_agg(to_jsonb(r) - 'ordinality' ORDER BY r.ordinality),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.get_debt_followup_dashboard(
    p_company_id,
    p_due_soon_days,
    p_critical_days,
    p_reminder_window_days,
    p_branch_id,
    COALESCE(p_limit, 10000)
  ) WITH ORDINALITY AS r;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_debt_followup_dashboard_json(uuid, integer, integer, integer, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_followup_dashboard_json(uuid, integer, integer, integer, uuid, integer) TO authenticated, service_role;

-- 2. Enable RLS & tenant-scoped policies on ALL 9 public sync/map tables
DO $$
DECLARE
  v_tbl text;
  v_has_company_id boolean;
  v_tables text[] := ARRAY[
    'sync_run_log',
    'sync_item_map',
    'sync_warehouse_map',
    'sync_reconcile_log',
    'sync_agent_heartbeat',
    'sync_dead_letter',
    'sync_doc_map',
    'sync_watermark',
    'efa_journal_map'
  ];
BEGIN
  FOREACH v_tbl IN ARRAY v_tables LOOP
    IF to_regclass('public.' || v_tbl) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_tbl);
      EXECUTE format('DROP POLICY IF EXISTS "allow_service_and_owner_%s" ON public.%I', v_tbl, v_tbl);

      SELECT EXISTS (
        SELECT 1
        FROM information_schema.columns c
        WHERE c.table_schema = 'public'
          AND c.table_name = v_tbl
          AND c.column_name = 'company_id'
      ) INTO v_has_company_id;

      IF v_has_company_id THEN
        EXECUTE format(
          'CREATE POLICY "allow_service_and_owner_%s" ON public.%I FOR ALL TO authenticated '
          'USING (public.is_super_admin() OR EXISTS (SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = %I.company_id AND ucr.role IN (''owner'', ''admin''))) '
          'WITH CHECK (public.is_super_admin() OR EXISTS (SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = %I.company_id AND ucr.role IN (''owner'', ''admin'')))',
          v_tbl, v_tbl, v_tbl, v_tbl
        );
      ELSE
        EXECUTE format(
          'CREATE POLICY "allow_service_and_owner_%s" ON public.%I FOR ALL TO authenticated '
          'USING (public.is_super_admin()) WITH CHECK (public.is_super_admin())',
          v_tbl, v_tbl
        );
      END IF;
    END IF;
  END LOOP;
END $$;

-- 3. Upgrade `party_balances_by_currency` (with security_invoker = true) &
--    `fn_canonical_party_currency_balances` to exclude ALL treasury/bank/exchange/inventory accounts
--    while preserving custom Al-Mizan MZ-* customer/supplier accounts!
CREATE OR REPLACE VIEW public.party_balances_by_currency
WITH (security_invoker = true) AS
WITH party_accts AS (
  SELECT a.id, a.company_id
  FROM public.accounts a
  WHERE a.deleted_at IS NULL
    AND (
      a.type IN ('asset', 'liability')
      OR a.code LIKE '121%'
      OR a.code LIKE 'MZ-121%'
      OR a.code LIKE '231%'
      OR a.code LIKE 'MZ-231%'
    )
    AND a.code NOT IN ('1200', '2200')
    AND a.code NOT LIKE '101%'
    AND a.code NOT LIKE '102%'
    AND a.code NOT LIKE '103%'
    AND a.code NOT LIKE '1120%'
    AND a.code NOT LIKE 'MZ-125%'
    AND a.code NOT LIKE 'MZ-132%'
    AND a.code NOT LIKE 'MZ-134%'
    AND a.code NOT LIKE 'MZ-135%'
    AND a.code NOT LIKE 'MZ-141%'
    AND a.code NOT LIKE 'MZ-143%'
    AND a.code NOT LIKE 'MZ-144%'
    AND NOT EXISTS (
      SELECT 1
      FROM public.cashboxes cb
      WHERE cb.company_id = a.company_id
        AND cb.account_id = a.id
    )
),
company_base AS (
  SELECT
    c.id AS company_id,
    UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')) AS base_currency
  FROM public.companies c
),
combined AS (
  SELECT
    jel.party_id,
    jel.company_id,
    UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) AS currency_code,
    SUM(
      CASE
        WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) <> COALESCE(cb.base_currency, 'SAR')
             AND COALESCE(jel.foreign_amount, 0) <> 0 THEN
          CASE WHEN jel.debit_amount >= jel.credit_amount THEN ABS(jel.foreign_amount) ELSE -ABS(jel.foreign_amount) END
        WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) <> COALESCE(cb.base_currency, 'SAR')
             AND COALESCE(jel.exchange_rate, 0) > 0 THEN
          CASE
            WHEN jel.debit_amount >= jel.credit_amount THEN
              public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount - jel.credit_amount, jel.exchange_rate)
            ELSE
              -public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount - jel.debit_amount, jel.exchange_rate)
          END
        ELSE
          jel.debit_amount - jel.credit_amount
      END
    ) AS balance,
    COUNT(*)::integer AS transaction_count,
    MAX(je.entry_date) AS last_activity_date
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN party_accts pa ON pa.id = jel.account_id AND pa.company_id = jel.company_id
  LEFT JOIN company_base cb ON cb.company_id = jel.company_id
  WHERE jel.deleted_at IS NULL
    AND jel.party_id IS NOT NULL
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
  GROUP BY jel.party_id, jel.company_id, UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
  UNION ALL
  SELECT
    ob.party_id,
    ob.company_id,
    UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) AS currency_code,
    SUM(CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END) AS balance,
    0 AS transaction_count,
    NULL::date AS last_activity_date
  FROM public.party_opening_balances ob
  LEFT JOIN company_base cb ON cb.company_id = ob.company_id
  GROUP BY ob.party_id, ob.company_id, UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
)
SELECT
  party_id,
  company_id,
  currency_code,
  ROUND(SUM(balance), 2)::numeric(14,2) AS balance,
  SUM(transaction_count)::integer AS transaction_count,
  MAX(last_activity_date) AS last_activity_date
FROM combined
GROUP BY party_id, company_id, currency_code;

CREATE OR REPLACE FUNCTION public.fn_canonical_party_currency_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  party_id uuid,
  party_type text,
  is_collectible boolean,
  currency_code text,
  currency_balance numeric,
  base_balance numeric,
  transaction_count integer,
  last_activity_date date
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_target_branch uuid;
  v_base_currency text := 'SAR';
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
    INTO v_base_currency
    FROM public.companies c
   WHERE c.id = p_company_id
   LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  RETURN QUERY
  WITH latest_rates AS (
    SELECT DISTINCT ON (UPPER(TRIM(lr.currency_code)))
      UPPER(TRIM(lr.currency_code)) AS cur,
      lr.rate_to_base
    FROM public.exchange_rates lr
    WHERE lr.company_id = p_company_id
      AND lr.effective_date <= CURRENT_DATE
    ORDER BY UPPER(TRIM(lr.currency_code)), lr.effective_date DESC, lr.created_at DESC
  ),
  ar_ap_accounts AS (
    SELECT a.id
    FROM public.accounts a
    WHERE a.company_id = p_company_id
      AND a.deleted_at IS NULL
      AND (
        a.type IN ('asset', 'liability')
        OR a.code LIKE '121%'
        OR a.code LIKE 'MZ-121%'
        OR a.code LIKE '231%'
        OR a.code LIKE 'MZ-231%'
      )
      AND a.code NOT IN ('1200', '2200')
      AND a.code NOT LIKE '101%'
      AND a.code NOT LIKE '102%'
      AND a.code NOT LIKE '103%'
      AND a.code NOT LIKE '1120%'
      AND a.code NOT LIKE 'MZ-125%'
      AND a.code NOT LIKE 'MZ-132%'
      AND a.code NOT LIKE 'MZ-134%'
      AND a.code NOT LIKE 'MZ-135%'
      AND a.code NOT LIKE 'MZ-141%'
      AND a.code NOT LIKE 'MZ-143%'
      AND a.code NOT LIKE 'MZ-144%'
      AND NOT EXISTS (
        SELECT 1
        FROM public.cashboxes cb
        WHERE cb.company_id = p_company_id
          AND cb.account_id = a.id
      )
  ),
  journal_by_cur AS (
    SELECT
      jel.party_id,
      UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS cur,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(jel.foreign_amount, 0) <> 0 THEN
            CASE WHEN jel.debit_amount >= jel.credit_amount THEN ABS(jel.foreign_amount) ELSE -ABS(jel.foreign_amount) END
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(jel.exchange_rate, 0) > 0 THEN
            CASE
              WHEN jel.debit_amount >= jel.credit_amount THEN
                public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount - jel.credit_amount, jel.exchange_rate)
              ELSE
                -public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount - jel.debit_amount, jel.exchange_rate)
            END
          ELSE
            jel.debit_amount - jel.credit_amount
        END
      ) AS cur_bal,
      COUNT(*)::integer AS tx_count,
      MAX(je.entry_date) AS last_date
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN ar_ap_accounts aa ON aa.id = jel.account_id
    JOIN public.parties pt ON pt.id = jel.party_id AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
    WHERE jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (
        v_target_branch IS NULL
        OR COALESCE(jel.branch_id, je.branch_id, pt.branch_id) = v_target_branch
      )
    GROUP BY jel.party_id, UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency))
  ),
  opening_by_cur AS (
    SELECT
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
      SUM(CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END) AS cur_bal,
      0::integer AS tx_count,
      NULL::date AS last_date
    FROM public.party_opening_balances ob
    JOIN public.parties pt ON pt.id = ob.party_id AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
    WHERE ob.company_id = p_company_id
      AND (
        v_target_branch IS NULL
        OR COALESCE(ob.branch_id, pt.branch_id) = v_target_branch
      )
    GROUP BY ob.party_id, UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
  ),
  merged AS (
    SELECT * FROM journal_by_cur
    UNION ALL
    SELECT * FROM opening_by_cur
  ),
  grouped AS (
    SELECT
      m.party_id,
      m.cur,
      ROUND(SUM(m.cur_bal), 2)::numeric(14,2) AS cur_bal,
      SUM(m.tx_count)::integer AS tx_count,
      MAX(m.last_date) AS last_date
    FROM merged m
    GROUP BY m.party_id, m.cur
  )
  SELECT
    g.party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    g.cur AS currency_code,
    g.cur_bal AS currency_balance,
    ROUND(
      CASE
        WHEN g.cur = v_base_currency THEN g.cur_bal
        WHEN g.cur_bal >= 0 THEN public.fn_to_base_amount(g.cur, g.cur_bal, lr.rate_to_base, v_base_currency)
        ELSE -public.fn_to_base_amount(g.cur, ABS(g.cur_bal), lr.rate_to_base, v_base_currency)
      END,
      2
    )::numeric(14,2) AS base_balance,
    g.tx_count AS transaction_count,
    g.last_date AS last_activity_date
  FROM grouped g
  JOIN public.parties p ON p.id = g.party_id AND p.company_id = p_company_id AND p.deleted_at IS NULL
  LEFT JOIN latest_rates lr ON lr.cur = g.cur
  WHERE (
    v_target_branch IS NULL
    OR (p.type = 'customer' AND p.branch_id = v_target_branch)
    OR (p.type <> 'customer' AND (p.branch_id = v_target_branch OR p.branch_id IS NULL))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) TO authenticated, service_role;

-- 4. Set security_invoker = true on sync monitoring views
DO $$
BEGIN
  IF to_regclass('public.v_sync_dashboard') IS NOT NULL THEN
    EXECUTE 'ALTER VIEW public.v_sync_dashboard SET (security_invoker = true)';
  END IF;
  IF to_regclass('public.v_sync_health') IS NOT NULL THEN
    EXECUTE 'ALTER VIEW public.v_sync_health SET (security_invoker = true)';
  END IF;
END $$;

-- 5. Revoke anon EXECUTE on ALL SECURITY DEFINER functions in public (closes all 23 advisor warnings)
DO $$
DECLARE
  v_rec record;
  v_public_allowlist text[] := ARRAY[
    'get_supplier_portal_rfq',
    'submit_supplier_portal_quote',
    'verify_supplier_portal_token',
    'get_public_supplier_rfq',
    'submit_public_supplier_quote'
  ];
BEGIN
  FOR v_rec IN
    SELECT p.oid::regprocedure AS sig, p.proname
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.prokind = 'f'
      AND p.prosecdef = true
      AND has_function_privilege('anon', p.oid, 'EXECUTE')
      AND NOT (p.proname = ANY(v_public_allowlist))
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', v_rec.sig);
  END LOOP;
END $$;

-- 6. Pin immutable search_path on ai_core helper functions
DO $$
BEGIN
  IF to_regprocedure('ai_core.normalize_arabic(text)') IS NOT NULL THEN
    EXECUTE 'ALTER FUNCTION ai_core.normalize_arabic(text) SET search_path = public, ai_core, pg_temp';
  END IF;
  IF to_regprocedure('ai_core.normalize_oem(text)') IS NOT NULL THEN
    EXECUTE 'ALTER FUNCTION ai_core.normalize_oem(text) SET search_path = public, ai_core, pg_temp';
  END IF;
END $$;

-- 7. Fix all 13 auth_rls_initplan policies to use (SELECT auth.uid())
DO $$
DECLARE
  v_tbl text;
  v_ai_tables text[] := ARRAY[
    'ai_analytics_snapshots',
    'ai_audit_and_feedback',
    'ai_automotive_relations',
    'ai_conversations',
    'ai_document_extractions',
    'ai_memories',
    'ai_memory_versions',
    'ai_messages',
    'ai_outbox_events',
    'ai_product_index',
    'ai_usage_and_budgets'
  ];
BEGIN
  FOREACH v_tbl IN ARRAY v_ai_tables LOOP
    IF to_regclass('ai_core.' || v_tbl) IS NOT NULL THEN
      EXECUTE format('DROP POLICY IF EXISTS tenant_access ON ai_core.%I', v_tbl);
      EXECUTE format(
        'CREATE POLICY tenant_access ON ai_core.%I FOR ALL TO authenticated '
        'USING (EXISTS (SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = %I.company_id)) '
        'WITH CHECK (EXISTS (SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = %I.company_id))',
        v_tbl, v_tbl, v_tbl
      );
    END IF;
  END LOOP;
END $$;

DROP POLICY IF EXISTS branch_edge_nodes_write_policy ON public.branch_edge_nodes;
CREATE POLICY branch_edge_nodes_write_policy ON public.branch_edge_nodes
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1
        FROM public.user_company_roles ucr
        WHERE ucr.user_id = (SELECT auth.uid())
          AND ucr.company_id = branch_edge_nodes.company_id
          AND ucr.role = ANY(ARRAY['owner'::text, 'admin'::text, 'manager'::text])
      )
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1
        FROM public.user_company_roles ucr
        WHERE ucr.user_id = (SELECT auth.uid())
          AND ucr.company_id = branch_edge_nodes.company_id
          AND ucr.role = ANY(ARRAY['owner'::text, 'admin'::text, 'manager'::text])
      )
    )
  );

DROP POLICY IF EXISTS system_backup_runs_write_policy ON public.system_backup_runs;
CREATE POLICY system_backup_runs_write_policy ON public.system_backup_runs
  FOR ALL TO authenticated
  USING (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1
        FROM public.user_company_roles ucr
        WHERE ucr.user_id = (SELECT auth.uid())
          AND ucr.company_id = system_backup_runs.company_id
          AND ucr.role = ANY(ARRAY['owner'::text, 'admin'::text, 'manager'::text])
      )
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1
        FROM public.user_company_roles ucr
        WHERE ucr.user_id = (SELECT auth.uid())
          AND ucr.company_id = system_backup_runs.company_id
          AND ucr.role = ANY(ARRAY['owner'::text, 'admin'::text, 'manager'::text])
      )
    )
  );

COMMIT;
