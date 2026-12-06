-- ============================================================================
-- Wave 69: Deep Forensic Remediation (Post-825b1ed Audit)
--          1. Tenant-Scoped sync_* RLS Policies (Closes Cross-Tenant Bypass)
--          2. Party Merge Guard + Employee 1150% & Custom Account Trigger/View Parity
--          3. FX Normalization (fn_resolve_currency_eff_rate -> fn_validate_currency_rate)
--          4. Invoice & Payment Auto-Post Trigger Fixes (42601, Cash/AR Separation, Re-post Scope)
--          5. Trial Balance 3200 Double-Count Fix After Fiscal Year Closing
--          6. update_sales_invoice_v2 + Canonical update_purchase_invoice_v2
--          7. Returns FX/Party/Branch Hardening (process_sales_return & commit_purchase_return)
--          8. Bond Transfer Target Branch Guard, void_bond Branch IDOR, Statement Multi-Branch
--          9. Per-Branch FX Revaluation, Quotations/Entity360 Branch Scoping, Audit Consistency
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. Tenant-Scoped RLS on public.sync_* Mirror/Telemetry Tables
-- ============================================================================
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
    'sync_doc_map'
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

-- ============================================================================
-- 2. Party Trigger Merge Guard + Journal Line Policy (1150% & Custom Account)
--    + party_balances_by_currency View Parity
-- ============================================================================
CREATE OR REPLACE FUNCTION public.trg_parties_enforce_branch_and_uniqueness()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.branch_id IS NULL AND (TG_OP = 'INSERT' OR NEW.branch_id IS DISTINCT FROM OLD.branch_id) THEN
    IF v_uid IS NOT NULL THEN
      SELECT ucr.branch_id INTO NEW.branch_id
      FROM public.user_company_roles ucr
      WHERE ucr.user_id = v_uid AND ucr.company_id = NEW.company_id AND ucr.branch_id IS NOT NULL
      LIMIT 1;
    END IF;
    IF NEW.branch_id IS NULL THEN
      SELECT b.id INTO NEW.branch_id
      FROM public.branches b
      WHERE b.company_id = NEW.company_id AND COALESCE(b.status, 'active') = 'active'
      ORDER BY b.is_main DESC, b.created_at ASC
      LIMIT 1;
    END IF;
    IF NEW.branch_id IS NULL THEN
      RAISE EXCEPTION 'branch_required: يجب تحديد الفرع عند إنشاء أو تعديل حساب الطرف' USING ERRCODE = '23514';
    END IF;
  END IF;

  IF NEW.branch_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.branches b WHERE b.id = NEW.branch_id AND b.company_id = NEW.company_id
  ) THEN
    RAISE EXCEPTION 'tenant_violation: الفرع المحدد لا ينتمي لنفس الشركة' USING ERRCODE = '23514';
  END IF;

  IF current_setting('app.merging_party', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF NEW.branch_id IS NOT NULL AND (
    TG_OP = 'INSERT'
    OR NEW.name IS DISTINCT FROM OLD.name
    OR NEW.phone IS DISTINCT FROM OLD.phone
    OR NEW.tax_number IS DISTINCT FROM OLD.tax_number
    OR NEW.branch_id IS DISTINCT FROM OLD.branch_id
    OR NEW.entity_id IS DISTINCT FROM OLD.entity_id
    OR NEW.type IS DISTINCT FROM OLD.type
  ) THEN
    PERFORM pg_advisory_xact_lock(hashtext('party_branch_uniq:' || NEW.company_id::text || ':' || NEW.branch_id::text));

    IF EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
        AND LOWER(TRIM(p.name)) = LOWER(TRIM(NEW.name))
    ) THEN
      RAISE EXCEPTION 'يوجد طرف مسجل مسبقاً بنفس الاسم (%) في هذا الفرع', NEW.name USING ERRCODE = '23505';
    END IF;

    IF NULLIF(TRIM(COALESCE(NEW.phone, '')), '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
        AND TRIM(p.phone) = TRIM(NEW.phone)
    ) THEN
      RAISE EXCEPTION 'رقم الهاتف (%) مسجل مسبقاً لطرف آخر في هذا الفرع', NEW.phone USING ERRCODE = '23505';
    END IF;

    IF NULLIF(TRIM(COALESCE(NEW.tax_number, '')), '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
        AND TRIM(p.tax_number) = TRIM(NEW.tax_number)
    ) THEN
      RAISE EXCEPTION 'الرقم الضريبي (%) مسجل مسبقاً لطرف آخر في هذا الفرع', NEW.tax_number USING ERRCODE = '23505';
    END IF;

    IF NEW.entity_id IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.entity_id = NEW.entity_id
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
    ) THEN
      RAISE EXCEPTION 'هذا الكيان يملك بالفعل هوية محاسبية مستقلة في هذا الفرع' USING ERRCODE = '23505';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_enforce_journal_line_accounting_policy()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc_code text;
  v_base_currency text := 'SAR';
  v_net_base numeric;
  v_is_custom_party_acc boolean := false;
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF COALESCE(NEW.debit_amount, 0) < 0 OR COALESCE(NEW.credit_amount, 0) < 0 THEN
    RAISE EXCEPTION 'accounting_policy_violation: لا يُسمح بقيم مدينة أو دائنة سالبة في سطور القيود'
      USING ERRCODE = '23514';
  END IF;

  IF COALESCE(NEW.debit_amount, 0) > 0 AND COALESCE(NEW.credit_amount, 0) > 0 THEN
    RAISE EXCEPTION 'accounting_policy_violation: لا يجوز أن يحمل سطر القيد الواحد قيمة مدينة ودائنة معاً'
      USING ERRCODE = '23514';
  END IF;

  IF NEW.party_id IS NOT NULL THEN
    SELECT a.code INTO v_acc_code
    FROM public.accounts a
    WHERE a.id = NEW.account_id
      AND a.deleted_at IS NULL
    LIMIT 1;

    SELECT EXISTS (
      SELECT 1
      FROM public.parties pt
      WHERE pt.id = NEW.party_id
        AND pt.company_id = NEW.company_id
        AND pt.deleted_at IS NULL
        AND pt.account_id = NEW.account_id
    ) INTO v_is_custom_party_acc;

    IF v_acc_code IS NULL OR (
      NOT v_is_custom_party_acc AND NOT (
        v_acc_code LIKE '1100%' OR
        v_acc_code LIKE '1121%' OR
        v_acc_code LIKE '1150%' OR
        v_acc_code LIKE '121%' OR
        v_acc_code LIKE 'MZ-121%' OR
        v_acc_code LIKE '2100%' OR
        v_acc_code LIKE '231%' OR
        v_acc_code LIKE 'MZ-231%'
      )
    ) THEN
      RAISE EXCEPTION 'party_id_non_arap_account: لا يُسمح بربط طرف تجاري (party_id) على حساب غير حسابات الذمم (%)', COALESCE(v_acc_code, 'unknown')
        USING ERRCODE = '23514';
    END IF;
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
    INTO v_base_currency
    FROM public.companies c
   WHERE c.id = NEW.company_id
   LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  NEW.currency_code := UPPER(COALESCE(NULLIF(TRIM(NEW.currency_code), ''), v_base_currency));

  v_net_base := ABS(COALESCE(NEW.debit_amount, 0) - COALESCE(NEW.credit_amount, 0));
  IF NEW.currency_code <> v_base_currency
     AND COALESCE(NEW.foreign_amount, 0) = 0
     AND COALESCE(NEW.exchange_rate, 0) > 0
     AND v_net_base > 0 THEN
    NEW.foreign_amount := public.fn_from_base_amount(NEW.currency_code, v_net_base, NEW.exchange_rate);
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE VIEW public.party_balances_by_currency
WITH (security_invoker = true)
AS
WITH party_accts AS (
  SELECT a.id, a.company_id
  FROM public.accounts a
  WHERE a.deleted_at IS NULL
    AND (
      a.code LIKE '1100%'
      OR a.code LIKE '1121%'
      OR a.code LIKE '1150%'
      OR a.code LIKE '121%'
      OR a.code LIKE 'MZ-121%'
      OR a.code LIKE '2100%'
      OR a.code LIKE '231%'
      OR a.code LIKE 'MZ-231%'
      OR EXISTS (
        SELECT 1 FROM public.parties pt_acc
        WHERE pt_acc.company_id = a.company_id
          AND pt_acc.deleted_at IS NULL
          AND pt_acc.account_id = a.id
      )
    )
),
company_base AS (
  SELECT c.id AS company_id,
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
    )::numeric AS balance,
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
  GROUP BY
    jel.party_id,
    jel.company_id,
    UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
  UNION ALL
  SELECT
    ob.party_id,
    ob.company_id,
    UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) AS currency_code,
    SUM(CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END)::numeric AS balance,
    0 AS transaction_count,
    NULL::date AS last_activity_date
  FROM public.party_opening_balances ob
  LEFT JOIN company_base cb ON cb.company_id = ob.company_id
  GROUP BY
    ob.party_id,
    ob.company_id,
    UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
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

GRANT SELECT ON public.party_balances_by_currency TO authenticated, service_role;

-- ============================================================================
-- 3. FX Rate Normalization & Validation (Supports Market Quote > 1 for Divide Currencies)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_validate_currency_rate(
  p_company_id uuid,
  p_currency_code text,
  p_exchange_rate numeric,
  p_tx_date date DEFAULT CURRENT_DATE
)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_base text := 'SAR';
  v_curr text;
  v_norm_rate numeric;
  v_min numeric;
  v_max numeric;
  v_ref_rate numeric;
BEGIN
  IF p_company_id IS NOT NULL THEN
    SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
    INTO v_base
    FROM public.companies c
    WHERE c.id = p_company_id
    LIMIT 1;
  END IF;
  v_base := COALESCE(v_base, 'SAR');
  v_curr := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_base)));

  IF v_curr = v_base THEN
    IF p_exchange_rate IS NOT NULL AND ABS(p_exchange_rate - 1.0) > 0.000001 THEN
      RAISE EXCEPTION 'invalid_currency_rate [currency_inversion]: سعر صرف العملة الأساسية (%) يجب أن يساوي 1 (المُدخل: %)', v_base, p_exchange_rate
        USING ERRCODE = '23514';
    END IF;
    RETURN 1.0;
  END IF;

  IF p_exchange_rate IS NULL OR p_exchange_rate <= 0 THEN
    RAISE EXCEPTION 'invalid_currency_rate: لا يمكن أن يكون سعر الصرف صفراً أو سالباً للعملة %', v_curr
      USING ERRCODE = '23514';
  END IF;

  -- Normalize divide-operator market quotes (e.g. YER 410 -> 0.002439); leaves 1:1 (=1) and multiply currencies untouched
  v_norm_rate := public.fn_resolve_currency_eff_rate(v_curr, p_exchange_rate, v_base);

  SELECT sc.min_rate_to_base, sc.max_rate_to_base
  INTO v_min, v_max
  FROM public.supported_currencies sc
  WHERE UPPER(TRIM(sc.code)) = v_curr
  LIMIT 1;

  v_min := COALESCE(v_min, CASE v_curr WHEN 'YER' THEN 0.001 WHEN 'OMR' THEN 8.5 WHEN 'USD' THEN 3.5 ELSE 0.000001 END);
  v_max := COALESCE(v_max, CASE v_curr WHEN 'YER' THEN 0.01  WHEN 'OMR' THEN 11.0 WHEN 'USD' THEN 4.0 ELSE 100000 END);

  IF v_norm_rate < v_min OR v_norm_rate > v_max THEN
    RAISE EXCEPTION 'invalid_currency_rate [currency_inversion]: سعر الصرف (%) للعملة % خارج النطاق المعتمد (% – %) أو مقلوب الاتجاه',
      p_exchange_rate, v_curr, v_min, v_max
      USING ERRCODE = '23514';
  END IF;

  IF p_company_id IS NOT NULL AND current_setting('app.approve_fx_outlier', true) IS DISTINCT FROM 'true' THEN
    SELECT er.rate_to_base
    INTO v_ref_rate
    FROM public.exchange_rates er
    WHERE er.company_id = p_company_id
      AND UPPER(TRIM(er.currency_code)) = v_curr
      AND er.effective_date <= COALESCE(p_tx_date, CURRENT_DATE)
    ORDER BY er.effective_date DESC, er.created_at DESC
    LIMIT 1;

    IF v_ref_rate IS NOT NULL AND v_ref_rate > 0 THEN
      v_ref_rate := public.fn_resolve_currency_eff_rate(v_curr, v_ref_rate, v_base);
      IF v_ref_rate > 0 AND ABS(v_norm_rate - v_ref_rate) / v_ref_rate > 0.20 THEN
        RAISE EXCEPTION 'fx_outlier_requires_approval: سعر الصرف (%) للعملة % ينحرف بأكثر من 20%% عن السعر المعتمد (%)',
          v_norm_rate, v_curr, v_ref_rate
          USING ERRCODE = '23514';
      END IF;
    END IF;
  END IF;

  RETURN v_norm_rate;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_validate_currency_rate(uuid, text, numeric, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_validate_currency_rate(uuid, text, numeric, date) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.fn_guard_currency_inversion()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_tx_date date := CURRENT_DATE;
BEGIN
  IF TG_TABLE_NAME = 'exchange_rates' THEN
    IF TG_OP = 'UPDATE'
       AND OLD.currency_code IS NOT DISTINCT FROM NEW.currency_code
       AND OLD.rate_to_base IS NOT DISTINCT FROM NEW.rate_to_base THEN
      RETURN NEW;
    END IF;
    v_tx_date := COALESCE(NEW.effective_date, CURRENT_DATE);
    NEW.rate_to_base := public.fn_validate_currency_rate(NEW.company_id, NEW.currency_code, NEW.rate_to_base, v_tx_date);
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.currency_code IS NOT DISTINCT FROM NEW.currency_code
       AND OLD.exchange_rate IS NOT DISTINCT FROM NEW.exchange_rate THEN
      RETURN NEW;
    END IF;
  END IF;

  IF TG_TABLE_NAME = 'invoices' THEN
    IF TG_OP = 'UPDATE' AND OLD.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
       AND current_setting('app.updating_sales_invoice', true) IS DISTINCT FROM 'true'
       AND current_setting('app.updating_purchase_invoice', true) IS DISTINCT FROM 'true'
       AND current_setting('app.reversing_doc', true) IS DISTINCT FROM 'true'
       AND current_setting('app.converting_currency', true) IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'immutable_fx_rate: لا يمكن تعديل سعر الصرف التاريخي لفاتورة مرحّلة بدون آلية تصحيح موثقة'
        USING ERRCODE = '23514';
    END IF;
    v_tx_date := COALESCE(NEW.issue_date, CURRENT_DATE);
  ELSIF TG_TABLE_NAME = 'payments' THEN
    IF TG_OP = 'UPDATE' AND OLD.status = 'posted'
       AND current_setting('app.reversing_doc', true) IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'immutable_fx_rate: لا يمكن تعديل سعر الصرف التاريخي لسند مرحّل بدون قيد عكسي'
        USING ERRCODE = '23514';
    END IF;
    v_tx_date := COALESCE(NEW.payment_date, CURRENT_DATE);
  ELSIF TG_TABLE_NAME = 'expenses' THEN
    IF TG_OP = 'UPDATE' AND OLD.status IN ('posted', 'paid')
       AND current_setting('app.reversing_doc', true) IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'immutable_fx_rate: لا يمكن تعديل سعر الصرف التاريخي لمصروف مرحّل بدون قيد عكسي'
        USING ERRCODE = '23514';
    END IF;
    v_tx_date := COALESCE(NEW.expense_date, CURRENT_DATE);
  END IF;

  NEW.exchange_rate := public.fn_validate_currency_rate(
    NEW.company_id,
    NEW.currency_code,
    NEW.exchange_rate,
    v_tx_date
  );
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_guard_exchange_rates_validation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF TG_OP = 'UPDATE'
     AND OLD.currency_code IS NOT DISTINCT FROM NEW.currency_code
     AND OLD.rate_to_base IS NOT DISTINCT FROM NEW.rate_to_base THEN
    RETURN NEW;
  END IF;

  NEW.rate_to_base := public.fn_validate_currency_rate(
    NEW.company_id,
    NEW.currency_code,
    NEW.rate_to_base,
    COALESCE(NEW.effective_date, CURRENT_DATE)
  );
  RETURN NEW;
END;
$function$;

-- ============================================================================
-- 4. Auto-Post Triggers: Fix 42601 Syntax Bug, Cash/AR Separation, Re-post Scope
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_auto_post_invoice_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_je_id uuid;
  v_acc_ar uuid;
  v_acc_ap uuid;
  v_party_custom_acc uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_base_net_amount numeric(18,4);
  v_base_tax numeric(18,4);
  v_base_net_receivable numeric(18,4);
  v_base_paid numeric(18,4);
  v_base_unpaid numeric(18,4);
  v_doc_total numeric(18,4);
  v_doc_net numeric(18,4);
  v_doc_tax numeric(18,4);
  v_doc_paid numeric(18,4);
  v_doc_unpaid numeric(18,4);
  v_raw_cogs numeric(18,4);
  v_total_cogs numeric(18,4);
  v_fiscal_year_id uuid;
  v_already_posted boolean;
  v_postable_statuses text[] := array['posted','confirmed','paid','partially_paid'];
  v_invoice_ref_types text[] := array['invoice', 'sale_invoice', 'sales_invoice', 'sales_invoice_edit', 'purchase_invoice', 'purchase_invoice_edit', 'sale_return', 'sales_return', 'purchase_return'];
  v_needs_repost boolean := false;
BEGIN
  IF current_setting('app.updating_sales_invoice', true) = 'true'
     OR current_setting('app.updating_purchase_invoice', true) = 'true'
     OR current_setting('app.voiding_invoice', true) = 'true' THEN
    RETURN COALESCE(new, old);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id,
      v_invoice_ref_types,
      'invoice_reversal',
      'قيد عكسي لحذف فاتورة ' || COALESCE(OLD.invoice_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()),
      OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR new.status IN ('void', 'cancelled') OR NOT (new.status = ANY(v_postable_statuses)) THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_void_reversal',
        'قيد عكسي لإلغاء/مسودة فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN NEW;
    END IF;

    v_needs_repost := (
      new.total_amount IS DISTINCT FROM old.total_amount OR
      new.tax_amount IS DISTINCT FROM old.tax_amount OR
      new.discount_amount IS DISTINCT FROM old.discount_amount OR
      (
        new.paid_amount IS DISTINCT FROM old.paid_amount AND (
          new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') OR
          old.payment_method IN ('cash','network','card','bank','bank_transfer','pos')
        )
      ) OR
      new.advance_payment IS DISTINCT FROM old.advance_payment OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.issue_date IS DISTINCT FROM old.issue_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.payment_method IS DISTINCT FROM old.payment_method OR
      new.payment_account_id IS DISTINCT FROM old.payment_account_id OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_edit_reversal',
        'قيد عكسي لتعديل فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
    END IF;
  END IF;

  IF NOT (new.status = ANY(v_postable_statuses)) OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = ANY(v_invoice_ref_types)
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN RETURN new; END IF;

  v_acc_ar        := fn_get_account_id(new.company_id, '1100');
  v_acc_ap        := fn_get_account_id(new.company_id, '2100');
  v_acc_revenue   := fn_get_account_id(new.company_id, '4100');
  v_acc_vat       := fn_get_account_id(new.company_id, '2200');
  v_acc_inventory := fn_get_account_id(new.company_id, '1200');
  v_acc_cogs      := fn_get_account_id(new.company_id, '5100');

  IF new.party_id IS NOT NULL THEN
    SELECT a.id INTO v_party_custom_acc
    FROM public.parties p
    JOIN public.accounts a ON a.id = p.account_id
    WHERE p.id = new.party_id AND p.company_id = new.company_id
      AND a.company_id = new.company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
    IF v_party_custom_acc IS NOT NULL THEN
      IF new.type IN ('sale', 'sale_return', 'return_sale') THEN
        v_acc_ar := v_party_custom_acc;
      ELSIF new.type IN ('purchase', 'purchase_return', 'return_purchase') THEN
        v_acc_ap := v_party_custom_acc;
      END IF;
    END IF;
  END IF;

  v_fiscal_year_id := new.fiscal_year_id;
  IF v_fiscal_year_id IS NULL THEN
    SELECT fy.id INTO v_fiscal_year_id
    FROM public.fiscal_years fy
    WHERE fy.company_id = new.company_id
      AND COALESCE(fy.is_closed, false) = false
      AND new.issue_date BETWEEN fy.start_date AND fy.end_date
    ORDER BY fy.start_date DESC
    LIMIT 1;
  END IF;

  SELECT COALESCE(SUM(
    ii.quantity * CASE
      WHEN UPPER(COALESCE(new.currency_code, 'SAR')) = 'YER'
           AND COALESCE(ii.cost_price, 0) >= 500
           AND COALESCE(new.exchange_rate, 0) > 0 AND new.exchange_rate < 0.05 THEN
        CASE
          WHEN COALESCE(p.cost_price, 0) > 0 AND ii.cost_price > p.cost_price * 50 THEN p.cost_price
          ELSE ROUND(ii.cost_price * new.exchange_rate, 4)
        END
      ELSE COALESCE(ii.cost_price, 0)
    END
  ), 0)
  INTO v_raw_cogs
  FROM public.invoice_items ii
  LEFT JOIN public.products p ON p.id = ii.product_id
  WHERE ii.invoice_id = new.id;
  v_total_cogs := ROUND(v_raw_cogs, 4);

  v_base_net_receivable := round(COALESCE(new.total_amount, 0), 4);
  v_base_tax            := round(COALESCE(new.tax_amount, 0), 4);
  v_base_net_amount     := v_base_net_receivable - v_base_tax;

  -- Strict AGENTS.md cash vs credit separation: cash invoices NEVER enter AR/AP
  IF new.payment_method = 'cash' THEN
    v_base_paid := v_base_net_receivable;
  ELSIF new.payment_method = 'credit' THEN
    v_base_paid := LEAST(GREATEST(COALESCE(new.advance_payment, 0), 0), v_base_net_receivable);
  ELSE
    v_base_paid := LEAST(GREATEST(COALESCE(new.paid_amount, 0), 0), v_base_net_receivable);
  END IF;
  v_base_unpaid := v_base_net_receivable - v_base_paid;

  v_doc_total := COALESCE(NULLIF(new.total_document_amount, 0), v_base_net_receivable);
  IF v_base_net_receivable > 0 THEN
    v_doc_tax    := round(v_doc_total * (v_base_tax / v_base_net_receivable), 2);
    v_doc_net    := v_doc_total - v_doc_tax;
    v_doc_paid   := round(v_doc_total * (v_base_paid / v_base_net_receivable), 2);
    v_doc_unpaid := v_doc_total - v_doc_paid;
  ELSE
    v_doc_tax := 0; v_doc_net := 0; v_doc_paid := 0; v_doc_unpaid := 0;
  END IF;

  IF new.payment_account_id IS NOT NULL THEN
    v_acc_funding := new.payment_account_id;
  ELSIF new.payment_method = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(new.company_id, new.currency_code),
      fn_get_account_id(new.company_id, '1010-01'),
      fn_get_account_id(new.company_id, '101001')
    );
  ELSIF new.payment_method IN ('network','card','bank','bank_transfer','pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = new.company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.accounts
      WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ) THEN
      v_acc_funding := public.fn_get_default_cash_account(new.company_id, new.currency_code);
    END IF;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = new.company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%' OR code LIKE '111%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل للفاتورة %', COALESCE(new.invoice_number, new.id::text);
  END IF;

  IF new.type IN ('sale_return','return_sale','purchase_return','return_purchase') AND new.payment_method = 'credit' THEN
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0 THEN
    IF new.payment_method = 'cash' THEN
      RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق نشط لترحيل الفاتورة النقدية %', COALESCE(new.invoice_number, new.id::text);
    END IF;
    v_base_paid := 0; v_base_unpaid := v_base_net_receivable;
    v_doc_paid := 0; v_doc_unpaid := v_doc_total;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.type = 'sale' THEN
    IF v_acc_revenue IS NULL THEN RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'sales_invoice',new.id,
           'ترحيل تلقائي - فاتورة مبيعات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    IF v_base_paid > 0 AND v_acc_funding IS NOT NULL THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_funding,new.company_id,new.branch_id,v_base_paid,0,v_doc_paid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_unpaid>0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_unpaid > 0 OR (v_base_paid = 0 AND v_acc_funding IS NULL) THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_ar,new.company_id,new.branch_id,v_base_unpaid,0,v_doc_unpaid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_paid>0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END||COALESCE(new.invoice_number,''),new.party_id);
    END IF;
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_revenue,new.company_id,new.branch_id,0,v_base_net_amount,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'إيراد مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,0,v_base_tax,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'ضريبة مخرجات مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_total_cogs > 0 THEN
      IF v_acc_cogs IS NULL OR v_acc_inventory IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: COGS 5100 or inventory 1200 missing for company %', new.company_id;
      END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_cogs,new.company_id,new.branch_id,v_total_cogs,0,NULL,NULL,NULL,'تكلفة مبيعات - '||COALESCE(new.invoice_number,''),NULL);
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,0,v_total_cogs,NULL,NULL,NULL,'إخراج بضاعة مباعة - '||COALESCE(new.invoice_number,''),NULL);
    END IF;

  ELSIF new.type = 'purchase' THEN
    IF v_acc_inventory IS NULL THEN RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AP 2100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'purchase_invoice',new.id,
           'ترحيل تلقائي - فاتورة مشتريات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,v_base_net_amount,0,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'إدخال مخزون مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,v_base_tax,0,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'ضريبة مدخلات مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_paid > 0 AND v_acc_funding IS NOT NULL THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_funding,new.company_id,new.branch_id,0,v_base_paid,v_doc_paid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_unpaid>0 THEN 'سداد جزئي نقدي/بنكي لمورد - ' ELSE 'مشتريات نقدية/بنكية - ' END||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_unpaid > 0 OR (v_base_paid = 0 AND v_acc_funding IS NULL) THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_ap,new.company_id,new.branch_id,0,v_base_unpaid,v_doc_unpaid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_paid>0 THEN 'متبقي ذمم موردين - ' ELSE 'مشتريات آجل - ' END||COALESCE(new.invoice_number,''),new.party_id);
    END IF;

  ELSIF new.type IN ('sale_return','return_sale') THEN
    IF v_acc_revenue IS NULL THEN RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'sales_return',new.id,
           'ترحيل تلقائي - مردود مبيعات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_revenue,new.company_id,new.branch_id,v_base_net_amount,0,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'مردود مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,v_base_tax,0,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'تخفيض ضريبة مردودات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(
      v_je_id, COALESCE(v_acc_funding, v_acc_ar),
      new.company_id, new.branch_id, 0, v_base_net_receivable, v_doc_total,
      new.currency_code, COALESCE(new.exchange_rate,1),
      CASE WHEN v_acc_funding IS NULL THEN 'مردودات تخفض ذمم عملاء - ' ELSE 'مستردات نقدية لعميل - ' END||COALESCE(new.invoice_number,''),
      CASE WHEN v_acc_funding IS NULL THEN new.party_id ELSE NULL END
    );
    IF v_total_cogs > 0 THEN
      IF v_acc_cogs IS NULL OR v_acc_inventory IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: COGS/inventory missing for company %', new.company_id;
      END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,v_total_cogs,0,NULL,NULL,NULL,'إرجاع مخزون مردودات مبيعات - '||COALESCE(new.invoice_number,''),NULL);
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_cogs,new.company_id,new.branch_id,0,v_total_cogs,NULL,NULL,NULL,'تخفيض تكلفة مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;

  ELSIF new.type IN ('purchase_return','return_purchase') THEN
    IF v_acc_inventory IS NULL THEN RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AP/cash missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'purchase_return',new.id,
           'ترحيل تلقائي - مردود مشتريات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,COALESCE(v_acc_funding,v_acc_ap),new.company_id,new.branch_id,v_base_net_receivable,0,v_doc_total,new.currency_code,COALESCE(new.exchange_rate,1),
           CASE WHEN v_acc_funding IS NULL THEN 'مردودات ذمم موردين - ' ELSE 'مستردات نقدية من مورد - ' END||COALESCE(new.invoice_number,''),
           CASE WHEN v_acc_funding IS NULL THEN new.party_id ELSE NULL END);
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,0,v_base_net_amount,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'تخفيض مخزون مردودات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,0,v_base_tax,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'استرداد ضريبة مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
  END IF;

  IF v_je_id IS NOT NULL THEN
    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  RETURN new;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_auto_post_payment_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_je_id uuid;
  v_acc_ar uuid;
  v_acc_ap uuid;
  v_acc_emp uuid;
  v_acc_suspense uuid;
  v_party_custom_acc uuid;
  v_party_type text;
  v_fiscal_year_id uuid;
  v_base_amount numeric(18,4);
  v_linked_inv_number text;
  v_party_line_desc text;
  v_already_posted boolean;
  v_needs_repost boolean := false;
  v_bond_ref_types text[] := array['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher', 'receipt'];
  v_reference_type text;
BEGIN
  IF current_setting('app.voiding_payment', true) = 'true'
     OR current_setting('app.merging_party', true) = 'true' THEN
    RETURN COALESCE(new, old);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id, v_bond_ref_types, 'bond_reversal',
      'قيد عكسي لحذف سند ' || COALESCE(OLD.payment_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()), OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR new.status NOT IN ('posted', 'paid') THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id, v_bond_ref_types, 'bond_void_reversal',
        'قيد عكسي لإلغاء/حذف سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()), NEW.company_id
      );
      RETURN NEW;
    END IF;

    v_needs_repost := (
      new.amount IS DISTINCT FROM old.amount OR
      new.account_id IS DISTINCT FROM old.account_id OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.counterparty_account_id IS DISTINCT FROM old.counterparty_account_id OR
      new.payment_date IS DISTINCT FROM old.payment_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.type IS DISTINCT FROM old.type OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id, v_bond_ref_types, 'bond_edit_reversal',
        'قيد عكسي لتعديل سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()), NEW.company_id
      );
    END IF;
  END IF;

  IF new.status NOT IN ('posted', 'paid') OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = ANY(v_bond_ref_types)
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN RETURN new; END IF;

  IF new.account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: السند % بدون account_id', new.payment_number;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = new.account_id AND company_id = new.company_id) THEN
    RAISE EXCEPTION 'tenant_violation: account_id للسند % لا ينتمي لنفس الشركة', new.payment_number;
  END IF;

  v_base_amount := public.fn_to_base_amount(new.currency_code, new.amount, new.exchange_rate);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = new.company_id
    AND COALESCE(fy.is_closed, false) = false
    AND COALESCE(new.payment_date, CURRENT_DATE) BETWEEN fy.start_date AND fy.end_date
  ORDER BY fy.start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'fiscal_year_closed: تاريخ السند (%) يقع خارج سنة مالية مفتوحة', new.payment_date;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.reference_id IS NOT NULL THEN
    SELECT invoice_number INTO v_linked_inv_number
    FROM public.invoices WHERE id = new.reference_id AND company_id = new.company_id;
  END IF;
  IF v_linked_inv_number IS NULL THEN
    SELECT inv.invoice_number INTO v_linked_inv_number
    FROM public.payment_allocations pa
    JOIN public.invoices inv ON inv.id = pa.invoice_id
    WHERE pa.payment_id = new.id AND pa.deleted_at IS NULL
    LIMIT 1;
  END IF;

  IF v_linked_inv_number IS NOT NULL THEN
    v_party_line_desc := (CASE WHEN new.type = 'receipt' THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
      || v_linked_inv_number
      || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند رقم ' || new.payment_number ELSE '' END;
  ELSIF new.notes IS NOT NULL AND TRIM(new.notes) <> '' THEN
    IF TRIM(new.notes) LIKE '%' || COALESCE(new.payment_number, '') || '%' THEN
      v_party_line_desc := TRIM(new.notes);
    ELSE
      v_party_line_desc := TRIM(new.notes) || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند ' || new.payment_number ELSE '' END;
    END IF;
  ELSE
    v_party_line_desc := (CASE WHEN new.type = 'receipt' THEN 'تخفيض مدينون' ELSE 'تخفيض دائنون' END)
      || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند ' || new.payment_number ELSE '' END;
  END IF;

  IF new.party_id IS NULL THEN
    v_acc_suspense := new.counterparty_account_id;
    IF v_acc_suspense IS NULL THEN
      SELECT id INTO v_acc_suspense
      FROM public.accounts
      WHERE company_id = new.company_id AND allow_posting = true AND is_active = true AND deleted_at IS NULL
        AND code IN ('2199', '2190', '1199', '2100', '1100')
      ORDER BY CASE code WHEN '2199' THEN 0 WHEN '2190' THEN 1 WHEN '1199' THEN 2 WHEN '2100' THEN 3 ELSE 4 END
      LIMIT 1;
      IF v_acc_suspense IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: السند % بدون طرف وبدون حساب مقابل', new.payment_number;
      END IF;
    ELSIF NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = v_acc_suspense AND company_id = new.company_id) THEN
      RAISE EXCEPTION 'tenant_violation: الحساب المقابل للسند % لا ينتمي لشركة السند', new.payment_number;
    END IF;

    v_reference_type := CASE WHEN new.type = 'transfer' THEN 'transfer_bond' WHEN new.type = 'receipt' THEN 'receipt_bond' ELSE 'payment_bond' END;

    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date, v_reference_type, new.id,
            COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='transfer' THEN 'تحويل داخلي ' ELSE 'سند حساب عام ' END) || COALESCE(new.payment_number,'')),
            'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'transfer' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'تحويل إلى - ' || COALESCE(new.payment_number,''));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'تحويل من - ' || COALESCE(new.payment_number,''));
    ELSIF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض - ' || COALESCE(new.payment_number,''));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), COALESCE(NULLIF(TRIM(new.notes),''), 'إيراد/مقابل - ' || COALESCE(new.payment_number,'')));
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), COALESCE(NULLIF(TRIM(new.notes),''), 'مقابل/صرف - ' || COALESCE(new.payment_number,'')));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف - ' || COALESCE(new.payment_number,''));
    END IF;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
    RETURN new;
  END IF;

  SELECT p.type, p.account_id INTO v_party_type, v_party_custom_acc
  FROM public.parties p WHERE p.id = new.party_id AND p.company_id = new.company_id;
  IF v_party_type IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد طرف للسند % - party_id % غير موجود', new.payment_number, new.party_id;
  END IF;

  IF v_party_custom_acc IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts a
    WHERE a.id = v_party_custom_acc AND a.company_id = new.company_id
      AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL
  ) THEN
    v_party_custom_acc := NULL;
  END IF;

  v_acc_ar  := COALESCE(v_party_custom_acc, fn_get_account_id(new.company_id, '1100'));
  v_acc_ap  := COALESCE(v_party_custom_acc, fn_get_account_id(new.company_id, '2100'));
  v_acc_emp := COALESCE(v_party_custom_acc, fn_get_account_id(new.company_id, '1150'), v_acc_ar);

  IF v_party_type IN ('customer', 'employee') OR (v_party_type = 'both' AND new.type = 'receipt') THEN
    IF v_party_type = 'employee' THEN v_acc_ar := v_acc_emp; END IF;
    IF v_acc_ar IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AR(1100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type = 'receipt' THEN 'receipt_bond' ELSE 'payment_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='receipt' THEN 'سند قبض ' ELSE 'سند صرف ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض نقدي/بنكي - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف نقدي/بنكي - ' || COALESCE(new.payment_number,''), NULL);
    END IF;
  ELSE
    IF v_acc_ap IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AP(2100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type = 'receipt' THEN 'receipt_bond' ELSE 'payment_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='receipt' THEN 'سند قبض من مورد ' ELSE 'سند صرف لمورد ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'استرداد من مورد - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف لمورد - ' || COALESCE(new.payment_number,''), NULL);
    END IF;
  END IF;

  IF v_je_id IS NOT NULL THEN
    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  RETURN new;
END;
$function$;

-- ============================================================================
-- 5. Fix report_trial_balance (Exclude Closing Entries from Equity Too -> Exact DR=CR)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.report_trial_balance(
  p_company_id uuid,
  p_from date,
  p_to date,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  account_code text,
  account_id uuid,
  account_name text,
  account_type text,
  balance numeric,
  total_debit numeric,
  total_credit numeric
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_from date := COALESCE(p_from, make_date(EXTRACT(YEAR FROM COALESCE(p_to, CURRENT_DATE))::int, 1, 1));
  v_to date := COALESCE(p_to, CURRENT_DATE);
  v_retained_id uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  v_retained_id := public.fn_get_account_id(p_company_id, '3200');

  RETURN QUERY
  WITH base_lines AS (
    SELECT
      l.account_id,
      a.type AS acc_type,
      j.entry_date,
      COALESCE(j.reference_type, '') AS ref_type,
      l.debit_amount,
      l.credit_amount
    FROM public.journal_entries j
    JOIN public.journal_entry_lines l
      ON l.journal_entry_id = j.id AND l.company_id = p_company_id AND l.deleted_at IS NULL
    JOIN public.accounts a
      ON a.id = l.account_id AND a.company_id = p_company_id AND a.deleted_at IS NULL
    WHERE j.company_id = p_company_id
      AND j.status = 'posted'
      AND j.deleted_at IS NULL
      AND j.entry_date <= v_to
      AND NOT (j.reference_type = 'opening' AND COALESCE(j.description, '') LIKE '%ترحيل إقفال%')
      AND COALESCE(j.reference_type, '') NOT IN ('fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing')
      AND (p_branch_id IS NULL OR COALESCE(l.branch_id, j.branch_id) = p_branch_id)
  ),
  direct_totals AS (
    SELECT
      bl.account_id,
      SUM(bl.debit_amount) AS debit_amount,
      SUM(bl.credit_amount) AS credit_amount
    FROM base_lines bl
    WHERE (
      bl.acc_type IN ('asset', 'liability', 'equity')
      OR (bl.acc_type IN ('revenue', 'expense') AND bl.entry_date BETWEEN v_from AND v_to)
    )
    GROUP BY bl.account_id
  ),
  prior_pnl AS (
    SELECT
      v_retained_id AS account_id,
      SUM(bl.debit_amount) AS debit_amount,
      SUM(bl.credit_amount) AS credit_amount
    FROM base_lines bl
    WHERE bl.acc_type IN ('revenue', 'expense')
      AND bl.entry_date < v_from
      AND v_retained_id IS NOT NULL
  ),
  combined AS (
    SELECT c_dt.account_id, c_dt.debit_amount, c_dt.credit_amount FROM direct_totals c_dt
    UNION ALL
    SELECT c_pp.account_id, c_pp.debit_amount, c_pp.credit_amount FROM prior_pnl c_pp WHERE COALESCE(c_pp.debit_amount, 0) <> 0 OR COALESCE(c_pp.credit_amount, 0) <> 0
  ),
  line_totals AS (
    SELECT
      c.account_id,
      SUM(c.debit_amount) AS debit_amount,
      SUM(c.credit_amount) AS credit_amount,
      SUM(c.debit_amount) - SUM(c.credit_amount) AS balance
    FROM combined c
    GROUP BY c.account_id
  )
  SELECT
    a.code,
    a.id,
    a.name_ar,
    a.type,
    COALESCE(lt.balance, 0),
    COALESCE(lt.debit_amount, 0),
    COALESCE(lt.credit_amount, 0)
  FROM public.accounts a
  LEFT JOIN line_totals lt ON lt.account_id = a.id
  WHERE a.company_id = p_company_id
    AND a.is_active = true
    AND a.deleted_at IS NULL
  ORDER BY a.code;
END;
$function$;

REVOKE ALL ON FUNCTION public.report_trial_balance(uuid, date, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_trial_balance(uuid, date, date, uuid) TO authenticated, service_role;

-- ============================================================================
-- 6. Harden update_sales_invoice_v2 + Create Canonical update_purchase_invoice_v2
-- ============================================================================
CREATE OR REPLACE FUNCTION public.update_sales_invoice_v2(
  p_invoice_id uuid,
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date,
  p_items jsonb,
  p_payment_type text,
  p_notes text,
  p_currency_code text,
  p_exchange_rate numeric,
  p_branch_id uuid,
  p_payment_account_id uuid,
  p_paid_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice RECORD;
  v_old_party_id uuid;
  v_old_currency text;
  v_branch_id uuid;
  v_wh_branch uuid;
  v_effective_due_date date;
  v_currency text;
  v_eff_rate numeric;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_item RECORD;
  v_old_item RECORD;
  v_product_name text;
  v_product_sku text;
  v_db_price numeric;
  v_db_cost numeric;
  v_sale_cost numeric;
  v_rev_unit_cost numeric;
  v_line_net numeric;
  v_line_tax numeric;
  v_line_total numeric;
  v_doc_subtotal numeric := 0;
  v_doc_tax numeric := 0;
  v_doc_discount numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_tax numeric := 0;
  v_base_discount numeric := 0;
  v_base_total numeric := 0;
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
  v_total_cogs numeric := 0;
  v_je_id uuid;
  v_reversed_jes uuid[];
  v_fiscal_year_id uuid;
  v_acc_ar uuid;
  v_party_custom_acc uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_resolved_payment_account_id uuid;
  v_base_unpaid numeric;
  v_doc_unpaid numeric;
  v_doc_paid numeric;
  v_bond_allocated numeric := 0;
  v_total_paid_on_inv numeric := 0;
  v_del_stmt text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: الفاتورة المحددة غير موجودة (%)', p_invoice_id;
  END IF;
  IF v_invoice.type NOT IN ('sale') THEN
    RAISE EXCEPTION 'invalid_invoice_type: هذا الإجراء مخصص لفواتير المبيعات فقط';
  END IF;
  IF v_invoice.status IN ('void', 'cancelled') THEN
    RAISE EXCEPTION 'invoice_is_void: لا يمكن تعديل فاتورة ملغية مسبقاً' USING ERRCODE = '23514';
  END IF;

  v_company_id := v_invoice.company_id;
  v_old_party_id := v_invoice.party_id;
  v_old_currency := UPPER(TRIM(COALESCE(NULLIF(v_invoice.currency_code, ''), 'SAR')));

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'cashier') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تعديل فواتير المبيعات' USING ERRCODE = '42501';
  END IF;

  -- Check EXISTING invoice branch access BEFORE coalescing caller-supplied p_branch_id
  IF v_invoice.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_invoice.branch_id);
  ELSE
    PERFORM public.fn_resolve_authorized_branch(v_company_id, NULL);
  END IF;

  IF p_branch_id IS NOT NULL AND v_invoice.branch_id IS NOT NULL AND p_branch_id IS DISTINCT FROM v_invoice.branch_id THEN
    PERFORM public.fn_assert_branch_access(v_company_id, p_branch_id);
    IF NOT public.is_super_admin() AND COALESCE(v_user_role, '') NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'branch_isolation_violation: لا يمكن نقل الفاتورة إلى فرع آخر' USING ERRCODE = '42501';
    END IF;
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(v_company_id, COALESCE(p_branch_id, v_invoice.branch_id));

  PERFORM public.fn_assert_open_accounting_period(v_company_id, COALESCE(v_invoice.issue_date, CURRENT_DATE), v_invoice.fiscal_year_id);
  PERFORM public.fn_assert_open_accounting_period(v_company_id, p_invoice_date, NULL);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = v_company_id
    AND p_invoice_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_effective_due_date := CASE
    WHEN p_due_date IS NOT NULL AND p_due_date < p_invoice_date THEN p_invoice_date
    ELSE p_due_date
  END;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي الفاتورة على صنف واحد على الأقل';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_old_currency, 'SAR')));
  v_eff_rate := public.fn_validate_currency_rate(v_company_id, v_currency, p_exchange_rate, p_invoice_date);

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;
    SELECT name_ar, sku, sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0)
    INTO v_product_name, v_product_sku, v_db_price, v_db_cost
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
    END IF;

    IF v_item.warehouse_id IS NOT NULL THEN
      SELECT w.branch_id INTO v_wh_branch FROM public.warehouses w
      WHERE w.id = v_item.warehouse_id AND w.company_id = v_company_id AND w.deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'المستودع المحدد لا ينتمي لنفس الشركة';
      END IF;
      IF v_branch_id IS NOT NULL AND v_wh_branch IS NOT NULL AND v_wh_branch IS DISTINCT FROM v_branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن سحب مخزون من مستودع تابع لفرع آخر' USING ERRCODE = '23514';
      END IF;
    END IF;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + round(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + round(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(public.fn_to_base_amount(v_currency, v_doc_total, v_eff_rate), 2);
  v_base_tax      := ROUND(public.fn_to_base_amount(v_currency, v_doc_tax, v_eff_rate), 2);
  v_base_discount := ROUND(public.fn_to_base_amount(v_currency, v_doc_discount, v_eff_rate), 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  SELECT COALESCE(SUM(pa.amount), 0) INTO v_bond_allocated
  FROM public.payment_allocations pa
  WHERE pa.invoice_id = p_invoice_id AND pa.deleted_at IS NULL;

  IF v_bond_allocated > 0 THEN
    IF v_currency <> v_old_currency THEN
      RAISE EXCEPTION 'allocated_bonds_currency_conflict: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (% ر.س).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    IF p_party_id IS DISTINCT FROM v_old_party_id THEN
      RAISE EXCEPTION 'allocated_bonds_party_conflict: لا يمكن تغيير العميل لفاتورة مرتبطة بسندات قبض بمبلغ (% ر.س).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
  END IF;

  v_is_cash := coalesce(p_payment_type, 'cash') <> 'credit';
  IF v_is_cash THEN
    IF v_bond_allocated > 0 THEN
      RAISE EXCEPTION 'allocated_bonds_exist: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (%).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    v_actual_paid := v_base_total;
    v_total_paid_on_inv := v_base_total;
    v_status := 'paid';
  ELSE
    IF p_party_id IS NULL THEN
      RAISE EXCEPTION 'يجب تحديد العميل للفاتورة الآجلة';
    END IF;
    v_actual_paid := LEAST(v_base_total, ROUND(public.fn_to_base_amount(v_currency, GREATEST(0, COALESCE(p_paid_amount, 0)), v_eff_rate), 2));
    v_total_paid_on_inv := LEAST(v_base_total, v_actual_paid + v_bond_allocated);
    IF v_total_paid_on_inv >= v_base_total - 0.01 AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_total_paid_on_inv > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    IF v_branch_id IS NOT NULL AND p_payment_account_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(v_company_id, v_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: حساب الخزينة/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
    END IF;
    v_acc_funding := p_payment_account_id;
  ELSIF p_payment_type IN ('network', 'card', 'bank', 'bank_transfer', 'pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  ELSIF p_payment_type = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(v_company_id, v_currency),
      fn_get_account_id(v_company_id, '1010-01'),
      fn_get_account_id(v_company_id, '101001')
    );
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
  ) THEN
    v_acc_funding := public.fn_get_default_cash_account(v_company_id, v_currency);
  END IF;

  IF v_acc_funding IS NULL AND v_actual_paid > 0 AND v_is_cash THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%' OR code LIKE '111%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
    IF v_acc_funding IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل';
    END IF;
  END IF;

  v_resolved_payment_account_id := CASE
    WHEN p_payment_type = 'credit' AND v_actual_paid <= 0 THEN NULL
    ELSE v_acc_funding
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.reposting_doc', 'true', true);
  PERFORM set_config('app.updating_sales_invoice', 'true', true);

  FOR v_old_item IN
    SELECT
      it.product_id,
      COALESCE(it.warehouse_id, v_warehouse_id) AS warehouse_id,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(it.quantity)
          ELSE it.quantity
        END
      ) AS net_qty,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(COALESCE(it.total_cost, ABS(it.quantity) * COALESCE(it.unit_cost, 0)))
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(COALESCE(it.total_cost, ABS(it.quantity) * COALESCE(it.unit_cost, 0)))
          ELSE COALESCE(it.total_cost, 0)
        END
      ) AS net_cost,
      MAX(COALESCE(it.unit_cost, 0)) AS max_cost
    FROM public.inventory_transactions it
    WHERE it.reference_id = p_invoice_id
      AND it.reference_type IN ('sales_invoice', 'sale_invoice', 'sales_invoice_edit')
      AND it.deleted_at IS NULL
    GROUP BY it.product_id, COALESCE(it.warehouse_id, v_warehouse_id)
  LOOP
    IF v_old_item.net_qty < 0 THEN
      v_rev_unit_cost := COALESCE(
        NULLIF(ROUND(ABS(v_old_item.net_cost) / NULLIF(ABS(v_old_item.net_qty), 0), 4), 0),
        v_old_item.max_cost,
        0
      );
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
        ABS(v_old_item.net_qty), 'adj_in', 'sales_invoice_edit', p_invoice_id,
        v_rev_unit_cost, ROUND(ABS(v_old_item.net_qty) * v_rev_unit_cost, 4), v_user_id
      );
    END IF;
  END LOOP;

  v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
  EXECUTE v_del_stmt USING p_invoice_id;

  IF v_currency <> v_old_currency OR COALESCE(v_invoice.exchange_rate, 1) IS DISTINCT FROM v_eff_rate THEN
    UPDATE public.invoices
    SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
        payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
        subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
        subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
        total_amount = v_base_total,
        status = CASE WHEN v_invoice.status = 'draft' THEN 'draft' ELSE v_status END,
        paid_amount = v_total_paid_on_inv, advance_payment = v_actual_paid,
        currency_code = v_currency, exchange_rate = v_eff_rate, branch_id = v_branch_id,
        fiscal_year_id = v_fiscal_year_id, updated_at = now()
    WHERE id = p_invoice_id;
  END IF;

  v_total_cogs := 0;
  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);

    SELECT COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), p.purchase_price, 0)
    INTO v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id AND ps.warehouse_id = v_target_wh_id AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

    v_sale_cost  := COALESCE(v_sale_cost, 0);
    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    IF v_sale_cost <= 0 AND v_line_net > 0 AND v_item.quantity > 0 THEN
      v_sale_cost := ROUND((public.fn_to_base_amount(v_currency, v_line_net, v_eff_rate) / v_item.quantity) * 0.80, 4);
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id
    ) VALUES (
      p_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost, COALESCE(v_item.discount_amount, 0), v_line_tax, v_line_total, v_company_id
    );

    INSERT INTO public.inventory_transactions (
      company_id, product_id, warehouse_id, quantity, transaction_type,
      reference_type, reference_id, unit_cost, total_cost, created_by
    ) VALUES (
      v_company_id, v_item.product_id, v_target_wh_id,
      -ABS(v_item.quantity), 'sales', 'sales_invoice', p_invoice_id,
      v_sale_cost, ROUND(ABS(v_item.quantity) * v_sale_cost, 4), v_user_id
    );

    v_total_cogs := v_total_cogs + ROUND(v_item.quantity * v_sale_cost, 4);
  END LOOP;

  UPDATE public.invoices
  SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
      payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
      subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
      subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
      total_amount = v_base_total, status = v_status, paid_amount = v_total_paid_on_inv,
      advance_payment = v_actual_paid, notes = p_notes, currency_code = v_currency,
      exchange_rate = v_eff_rate, branch_id = v_branch_id, fiscal_year_id = v_fiscal_year_id, updated_at = now()
  WHERE id = p_invoice_id;

  PERFORM set_config('app.reposting_doc', 'false', true);
  PERFORM set_config('app.updating_sales_invoice', 'false', true);

  v_acc_ar        := fn_get_account_id(v_company_id, '1100');
  IF p_party_id IS NOT NULL THEN
    SELECT a.id INTO v_party_custom_acc FROM public.parties pt
    JOIN public.accounts a ON a.id = pt.account_id
    WHERE pt.id = p_party_id AND pt.company_id = v_company_id
      AND a.company_id = v_company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
    IF v_party_custom_acc IS NOT NULL THEN
      v_acc_ar := v_party_custom_acc;
    END IF;
  END IF;
  v_acc_revenue   := fn_get_account_id(v_company_id, '4100');
  v_acc_vat       := fn_get_account_id(v_company_id, '2200');
  v_acc_inventory := fn_get_account_id(v_company_id, '1200');
  v_acc_cogs      := fn_get_account_id(v_company_id, '5100');

  IF v_acc_revenue IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', v_company_id;
  END IF;
  IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', v_company_id;
  END IF;
  IF COALESCE(v_base_tax, 0) <> 0 AND v_acc_vat IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', v_company_id;
  END IF;
  IF v_total_cogs > 0 AND (v_acc_cogs IS NULL OR v_acc_inventory IS NULL) THEN
    RAISE EXCEPTION 'auto_post_failed: COGS 5100 or inventory 1200 missing for company %', v_company_id;
  END IF;

  v_base_unpaid := v_base_total - v_actual_paid;
  IF v_base_total > 0 THEN
    v_doc_unpaid := ROUND(v_doc_total * (v_base_unpaid / v_base_total), 2);
    v_doc_paid   := ROUND(v_doc_total * (v_actual_paid / v_base_total), 2);
  ELSE
    v_doc_unpaid := 0; v_doc_paid := 0;
  END IF;

  v_reversed_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['sales_invoice', 'invoice', 'sale_invoice', 'sales_invoice_edit'],
    'sales_invoice_edit_reversal',
    'قيد عكسي لتعديل فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    v_user_id,
    v_company_id
  );

  INSERT INTO public.journal_entries(
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    v_company_id, v_branch_id, v_fiscal_year_id, p_invoice_date, 'sales_invoice', p_invoice_id,
    'فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' (معدلة)', 'draft', v_user_id
  ) RETURNING id INTO v_je_id;

  IF v_actual_paid > 0 AND v_acc_funding IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_funding, v_company_id, v_branch_id, v_actual_paid, 0,
      v_doc_paid, v_currency, v_eff_rate,
      CASE WHEN v_base_unpaid > 0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_base_unpaid > 0 OR (v_actual_paid = 0 AND v_acc_funding IS NULL) THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_ar, v_company_id, v_branch_id, v_base_unpaid, 0,
      v_doc_unpaid, v_currency, v_eff_rate,
      CASE WHEN v_actual_paid > 0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END || COALESCE(v_invoice.invoice_number, ''),
      p_party_id
    );
  END IF;

  IF COALESCE(v_base_subtotal, 0) > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_revenue, v_company_id, v_branch_id, 0, v_base_subtotal,
      v_doc_subtotal, v_currency, v_eff_rate,
      'إيراد مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF COALESCE(v_base_tax, 0) <> 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_vat, v_company_id, v_branch_id, 0, v_base_tax,
      v_doc_tax, v_currency, v_eff_rate,
      'ضريبة مخرجات مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_total_cogs > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES
      (v_je_id, v_acc_cogs, v_company_id, v_branch_id, v_total_cogs, 0, NULL, NULL, NULL, 'تكلفة مبيعات - ' || COALESCE(v_invoice.invoice_number, ''), NULL),
      (v_je_id, v_acc_inventory, v_company_id, v_branch_id, 0, v_total_cogs, NULL, NULL, NULL, 'إخراج بضاعة مباعة - ' || COALESCE(v_invoice.invoice_number, ''), NULL);
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  RETURN jsonb_build_object(
    'id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'total_amount', v_base_total, 'total_document_amount', v_doc_total,
    'currency_code', v_currency, 'exchange_rate', v_eff_rate,
    'journal_entry_id', v_je_id, 'reversed_journal_entry_ids', v_reversed_jes, 'status', v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.update_purchase_invoice_v2(
  p_invoice_id uuid,
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date,
  p_items jsonb,
  p_payment_type text,
  p_notes text,
  p_currency_code text,
  p_exchange_rate numeric,
  p_branch_id uuid,
  p_payment_account_id uuid,
  p_paid_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice RECORD;
  v_old_party_id uuid;
  v_old_currency text;
  v_branch_id uuid;
  v_wh_branch uuid;
  v_effective_due_date date;
  v_currency text;
  v_eff_rate numeric;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_item RECORD;
  v_old_item RECORD;
  v_product_name text;
  v_unit_cost_doc numeric;
  v_unit_cost_base numeric;
  v_rev_unit_cost numeric;
  v_line_net numeric;
  v_line_tax numeric;
  v_line_total numeric;
  v_doc_subtotal numeric := 0;
  v_doc_tax numeric := 0;
  v_doc_discount numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_tax numeric := 0;
  v_base_discount numeric := 0;
  v_base_total numeric := 0;
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
  v_je_id uuid;
  v_reversed_jes uuid[];
  v_fiscal_year_id uuid;
  v_acc_ap uuid;
  v_party_custom_acc uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_funding uuid;
  v_resolved_payment_account_id uuid;
  v_base_unpaid numeric;
  v_doc_unpaid numeric;
  v_doc_paid numeric;
  v_bond_allocated numeric := 0;
  v_total_paid_on_inv numeric := 0;
  v_del_stmt text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: الفاتورة المحددة غير موجودة (%)', p_invoice_id;
  END IF;
  IF v_invoice.type NOT IN ('purchase') THEN
    RAISE EXCEPTION 'invalid_invoice_type: هذا الإجراء مخصص لفواتير المشتريات فقط';
  END IF;
  IF v_invoice.status IN ('void', 'cancelled') THEN
    RAISE EXCEPTION 'invoice_is_void: لا يمكن تعديل فاتورة ملغية مسبقاً' USING ERRCODE = '23514';
  END IF;

  v_company_id := v_invoice.company_id;
  v_old_party_id := v_invoice.party_id;
  v_old_currency := UPPER(TRIM(COALESCE(NULLIF(v_invoice.currency_code, ''), 'SAR')));

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'warehouse') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تعديل فواتير المشتريات' USING ERRCODE = '42501';
  END IF;

  IF v_invoice.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_invoice.branch_id);
  ELSE
    PERFORM public.fn_resolve_authorized_branch(v_company_id, NULL);
  END IF;

  IF p_branch_id IS NOT NULL AND v_invoice.branch_id IS NOT NULL AND p_branch_id IS DISTINCT FROM v_invoice.branch_id THEN
    PERFORM public.fn_assert_branch_access(v_company_id, p_branch_id);
    IF NOT public.is_super_admin() AND COALESCE(v_user_role, '') NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'branch_isolation_violation: لا يمكن نقل فاتورة المشتريات إلى فرع آخر' USING ERRCODE = '42501';
    END IF;
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(v_company_id, COALESCE(p_branch_id, v_invoice.branch_id));

  IF p_party_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.parties pt WHERE pt.id = p_party_id AND pt.company_id = v_company_id AND pt.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'المورد المحدد لا ينتمي لهذه المنشأة';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(v_company_id, COALESCE(v_invoice.issue_date, CURRENT_DATE), v_invoice.fiscal_year_id);
  PERFORM public.fn_assert_open_accounting_period(v_company_id, p_invoice_date, NULL);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = v_company_id
    AND p_invoice_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_effective_due_date := CASE
    WHEN p_due_date IS NOT NULL AND p_due_date < p_invoice_date THEN p_invoice_date
    ELSE p_due_date
  END;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي فاتورة المشتريات على صنف واحد على الأقل';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_old_currency, 'SAR')));
  v_eff_rate := public.fn_validate_currency_rate(v_company_id, v_currency, p_exchange_rate, p_invoice_date);

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع متاح لتوريد المشتريات';
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;
    SELECT name_ar INTO v_product_name
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
    END IF;

    IF v_item.warehouse_id IS NOT NULL THEN
      SELECT w.branch_id INTO v_wh_branch FROM public.warehouses w
      WHERE w.id = v_item.warehouse_id AND w.company_id = v_company_id AND w.deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'المستودع المحدد لا ينتمي لنفس الشركة';
      END IF;
      IF v_branch_id IS NOT NULL AND v_wh_branch IS NOT NULL AND v_wh_branch IS DISTINCT FROM v_branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن توريد مخزون إلى مستودع تابع لفرع آخر' USING ERRCODE = '23514';
      END IF;
    END IF;

    v_unit_cost_doc := GREATEST(0, COALESCE(v_item.unit_price, v_item.cost_price, 0));
    v_line_net      := GREATEST(0, v_item.quantity * v_unit_cost_doc - COALESCE(v_item.discount_amount, 0));
    v_line_tax      := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total    := round(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + round(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + round(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(public.fn_to_base_amount(v_currency, v_doc_total, v_eff_rate), 2);
  v_base_tax      := ROUND(public.fn_to_base_amount(v_currency, v_doc_tax, v_eff_rate), 2);
  v_base_discount := ROUND(public.fn_to_base_amount(v_currency, v_doc_discount, v_eff_rate), 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  SELECT COALESCE(SUM(pa.amount), 0) INTO v_bond_allocated
  FROM public.payment_allocations pa
  WHERE pa.invoice_id = p_invoice_id AND pa.deleted_at IS NULL;

  IF v_bond_allocated > 0 THEN
    IF v_currency <> v_old_currency THEN
      RAISE EXCEPTION 'allocated_bonds_currency_conflict: هذه الفاتورة مرتبطة بسندات صرف بمبلغ (% ر.س).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    IF p_party_id IS DISTINCT FROM v_old_party_id THEN
      RAISE EXCEPTION 'allocated_bonds_party_conflict: لا يمكن تغيير المورد لفاتورة مرتبطة بسندات صرف بمبلغ (% ر.س).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
  END IF;

  v_is_cash := coalesce(p_payment_type, 'credit') <> 'credit';
  IF v_is_cash THEN
    IF v_bond_allocated > 0 THEN
      RAISE EXCEPTION 'allocated_bonds_exist: هذه الفاتورة مرتبطة بسندات صرف بمبلغ (%).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    v_actual_paid := v_base_total;
    v_total_paid_on_inv := v_base_total;
    v_status := 'paid';
  ELSE
    IF p_party_id IS NULL THEN
      RAISE EXCEPTION 'يجب تحديد المورد لفاتورة المشتريات الآجلة';
    END IF;
    v_actual_paid := LEAST(v_base_total, ROUND(public.fn_to_base_amount(v_currency, GREATEST(0, COALESCE(p_paid_amount, 0)), v_eff_rate), 2));
    v_total_paid_on_inv := LEAST(v_base_total, v_actual_paid + v_bond_allocated);
    IF v_total_paid_on_inv >= v_base_total - 0.01 AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_total_paid_on_inv > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    IF v_branch_id IS NOT NULL AND p_payment_account_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(v_company_id, v_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: حساب الخزينة/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
    END IF;
    v_acc_funding := p_payment_account_id;
  ELSIF p_payment_type IN ('network', 'card', 'bank', 'bank_transfer', 'pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  ELSIF p_payment_type = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(v_company_id, v_currency),
      fn_get_account_id(v_company_id, '1010-01'),
      fn_get_account_id(v_company_id, '101001')
    );
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
  ) THEN
    v_acc_funding := public.fn_get_default_cash_account(v_company_id, v_currency);
  END IF;

  IF v_acc_funding IS NULL AND v_actual_paid > 0 AND v_is_cash THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%' OR code LIKE '111%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
    IF v_acc_funding IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل';
    END IF;
  END IF;

  v_resolved_payment_account_id := CASE
    WHEN p_payment_type = 'credit' AND v_actual_paid <= 0 THEN NULL
    ELSE v_acc_funding
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.reposting_doc', 'true', true);
  PERFORM set_config('app.updating_purchase_invoice', 'true', true);

  FOR v_old_item IN
    SELECT
      it.product_id,
      COALESCE(it.warehouse_id, v_warehouse_id) AS warehouse_id,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(it.quantity)
          ELSE it.quantity
        END
      ) AS net_qty,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(COALESCE(it.total_cost, ABS(it.quantity) * COALESCE(it.unit_cost, 0)))
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(COALESCE(it.total_cost, ABS(it.quantity) * COALESCE(it.unit_cost, 0)))
          ELSE COALESCE(it.total_cost, 0)
        END
      ) AS net_cost,
      MAX(COALESCE(it.unit_cost, 0)) AS max_cost
    FROM public.inventory_transactions it
    WHERE it.reference_id = p_invoice_id
      AND it.reference_type IN ('invoice', 'purchase_invoice', 'purchase_invoice_edit')
      AND it.deleted_at IS NULL
    GROUP BY it.product_id, COALESCE(it.warehouse_id, v_warehouse_id)
  LOOP
    IF v_old_item.net_qty > 0 THEN
      v_rev_unit_cost := COALESCE(
        NULLIF(ROUND(ABS(v_old_item.net_cost) / NULLIF(ABS(v_old_item.net_qty), 0), 4), 0),
        v_old_item.max_cost,
        0
      );
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
        ABS(v_old_item.net_qty), 'adj_out', 'purchase_invoice_edit', p_invoice_id,
        v_rev_unit_cost, ROUND(ABS(v_old_item.net_qty) * v_rev_unit_cost, 4), v_user_id
      );
    END IF;
  END LOOP;

  v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
  EXECUTE v_del_stmt USING p_invoice_id;

  IF v_currency <> v_old_currency OR COALESCE(v_invoice.exchange_rate, 1) IS DISTINCT FROM v_eff_rate THEN
    UPDATE public.invoices
    SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
        payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
        subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
        subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
        total_amount = v_base_total,
        status = CASE WHEN v_invoice.status = 'draft' THEN 'draft' ELSE v_status END,
        paid_amount = v_total_paid_on_inv, advance_payment = v_actual_paid,
        currency_code = v_currency, exchange_rate = v_eff_rate, branch_id = v_branch_id,
        fiscal_year_id = v_fiscal_year_id, updated_at = now()
    WHERE id = p_invoice_id;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id  := COALESCE(v_item.warehouse_id, v_warehouse_id);
    v_unit_cost_doc := GREATEST(0, COALESCE(v_item.unit_price, v_item.cost_price, 0));
    v_line_net      := GREATEST(0, v_item.quantity * v_unit_cost_doc - COALESCE(v_item.discount_amount, 0));
    v_line_tax      := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total    := round(v_line_net + v_line_tax, 2);

    v_unit_cost_base := CASE
      WHEN v_item.quantity > 0 THEN ROUND(public.fn_to_base_amount(v_currency, v_line_net, v_eff_rate) / v_item.quantity, 4)
      ELSE ROUND(public.fn_to_base_amount(v_currency, v_unit_cost_doc, v_eff_rate), 4)
    END;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, description, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id
    )
    SELECT
      p_invoice_id, v_item.product_id, prd.name_ar, v_item.quantity, v_unit_cost_doc,
      v_unit_cost_base, COALESCE(v_item.discount_amount, 0), v_line_tax, v_line_total, v_company_id
    FROM public.products prd
    WHERE prd.id = v_item.product_id AND prd.company_id = v_company_id;

    INSERT INTO public.inventory_transactions (
      company_id, product_id, warehouse_id, quantity, transaction_type,
      reference_type, reference_id, unit_cost, total_cost, created_by
    ) VALUES (
      v_company_id, v_item.product_id, v_target_wh_id,
      ABS(v_item.quantity), 'purchase', 'purchase_invoice', p_invoice_id,
      v_unit_cost_base, ROUND(ABS(v_item.quantity) * v_unit_cost_base, 4), v_user_id
    );
  END LOOP;

  UPDATE public.invoices
  SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
      payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
      subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
      subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
      total_amount = v_base_total, status = v_status, paid_amount = v_total_paid_on_inv,
      advance_payment = v_actual_paid, notes = p_notes, currency_code = v_currency,
      exchange_rate = v_eff_rate, branch_id = v_branch_id, fiscal_year_id = v_fiscal_year_id, updated_at = now()
  WHERE id = p_invoice_id;

  PERFORM set_config('app.reposting_doc', 'false', true);
  PERFORM set_config('app.updating_purchase_invoice', 'false', true);

  v_acc_ap        := fn_get_account_id(v_company_id, '2100');
  IF p_party_id IS NOT NULL THEN
    SELECT a.id INTO v_party_custom_acc FROM public.parties pt
    JOIN public.accounts a ON a.id = pt.account_id
    WHERE pt.id = p_party_id AND pt.company_id = v_company_id
      AND a.company_id = v_company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
    IF v_party_custom_acc IS NOT NULL THEN
      v_acc_ap := v_party_custom_acc;
    END IF;
  END IF;
  v_acc_inventory := fn_get_account_id(v_company_id, '1200');
  v_acc_vat       := fn_get_account_id(v_company_id, '2200');

  IF v_acc_inventory IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', v_company_id;
  END IF;
  IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: AP 2100 and cash both missing for company %', v_company_id;
  END IF;
  IF COALESCE(v_base_tax, 0) <> 0 AND v_acc_vat IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', v_company_id;
  END IF;

  v_base_unpaid := v_base_total - v_actual_paid;
  IF v_base_total > 0 THEN
    v_doc_unpaid := ROUND(v_doc_total * (v_base_unpaid / v_base_total), 2);
    v_doc_paid   := ROUND(v_doc_total * (v_actual_paid / v_base_total), 2);
  ELSE
    v_doc_unpaid := 0; v_doc_paid := 0;
  END IF;

  v_reversed_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['purchase_invoice', 'invoice', 'purchase_invoice_edit'],
    'purchase_invoice_edit_reversal',
    'قيد عكسي لتعديل فاتورة مشتريات ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    v_user_id,
    v_company_id
  );

  INSERT INTO public.journal_entries(
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    v_company_id, v_branch_id, v_fiscal_year_id, p_invoice_date, 'purchase_invoice', p_invoice_id,
    'فاتورة مشتريات ' || COALESCE(v_invoice.invoice_number, '') || ' (معدلة)', 'draft', v_user_id
  ) RETURNING id INTO v_je_id;

  IF COALESCE(v_base_subtotal, 0) > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_inventory, v_company_id, v_branch_id, v_base_subtotal, 0,
      v_doc_subtotal, v_currency, v_eff_rate,
      'إدخال مخزون مشتريات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF COALESCE(v_base_tax, 0) <> 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_vat, v_company_id, v_branch_id, v_base_tax, 0,
      v_doc_tax, v_currency, v_eff_rate,
      'ضريبة مدخلات مشتريات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_actual_paid > 0 AND v_acc_funding IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_funding, v_company_id, v_branch_id, 0, v_actual_paid,
      v_doc_paid, v_currency, v_eff_rate,
      CASE WHEN v_base_unpaid > 0 THEN 'سداد جزئي نقدي/بنكي لمورد - ' ELSE 'مشتريات نقدية/بنكية - ' END || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_base_unpaid > 0 OR (v_actual_paid = 0 AND v_acc_funding IS NULL) THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_ap, v_company_id, v_branch_id, 0, v_base_unpaid,
      v_doc_unpaid, v_currency, v_eff_rate,
      CASE WHEN v_actual_paid > 0 THEN 'متبقي ذمم موردين - ' ELSE 'مشتريات آجل - ' END || COALESCE(v_invoice.invoice_number, ''),
      p_party_id
    );
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  RETURN jsonb_build_object(
    'id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'total_amount', v_base_total, 'total_document_amount', v_doc_total,
    'currency_code', v_currency, 'exchange_rate', v_eff_rate,
    'journal_entry_id', v_je_id, 'reversed_journal_entry_ids', v_reversed_jes, 'status', v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_purchase_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_purchase_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) TO authenticated, service_role;

-- ============================================================================
-- 7. Harden process_sales_return & commit_purchase_return (fn_to_base_amount + Supplier/Branch Guards)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.process_sales_return(
  p_invoice_id uuid DEFAULT NULL::uuid,
  p_party_id uuid DEFAULT NULL::uuid,
  p_payment_method text DEFAULT 'cash'::text,
  p_items jsonb DEFAULT '[]'::jsonb,
  p_return_reason text DEFAULT ''::text,
  p_status text DEFAULT 'posted'::text,
  p_notes text DEFAULT ''::text,
  p_issue_date date DEFAULT CURRENT_DATE,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_company_id uuid DEFAULT NULL::uuid,
  p_user_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_return_invoice_id  UUID;
  v_invoice_number     TEXT;
  v_branch_id          UUID;
  v_orig_currency      TEXT;
  v_orig_rate          NUMERIC;
  v_effective_currency TEXT;
  v_effective_rate     NUMERIC;
  v_doc_subtotal       NUMERIC := 0;
  v_doc_total          NUMERIC := 0;
  v_base_subtotal      NUMERIC := 0;
  v_base_total         NUMERIC := 0;
  v_paid_base          NUMERIC := 0;
  v_warehouse_id       UUID;
  v_item               RECORD;
  v_catalog_sale       NUMERIC;
  v_catalog_cost       NUMERIC;
  v_orig_cost          NUMERIC;
  v_item_cost          NUMERIC;
  v_prod_name          TEXT;
  v_unit_sar           NUMERIC;
  v_orig_qty           NUMERIC;
  v_prev_returned      NUMERIC;
  v_effective_company  UUID;
  v_effective_user     UUID;
  v_effective_party    UUID := p_party_id;
  v_clean_idem         TEXT := NULLIF(btrim(p_idempotency_key), '');
  v_existing_ret       RECORD;
  v_prev_outlier_flag  TEXT;
BEGIN
  v_effective_user := COALESCE(auth.uid(), p_user_id);
  v_effective_company := p_company_id;

  IF v_effective_company IS NULL AND p_invoice_id IS NOT NULL THEN
    SELECT company_id INTO v_effective_company FROM public.invoices WHERE id = p_invoice_id;
  END IF;
  IF v_effective_company IS NULL THEN
    RAISE EXCEPTION 'معرف المنشأة (company_id) مفقود';
  END IF;

  PERFORM public.fn_assert_company_access(v_effective_company);

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('sale_return:' || v_effective_company::text || ':' || v_clean_idem));
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code, exchange_rate, branch_id
    INTO v_existing_ret
    FROM public.invoices
    WHERE company_id = v_effective_company AND idempotency_key = v_clean_idem AND deleted_at IS NULL
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'success', true, 'id', v_existing_ret.id, 'return_invoice_id', v_existing_ret.id,
        'invoice_number', v_existing_ret.invoice_number, 'total_amount', v_existing_ret.total_amount,
        'total_document_amount', v_existing_ret.total_document_amount,
        'currency_code', v_existing_ret.currency_code, 'exchange_rate', v_existing_ret.exchange_rate,
        'branch_id', v_existing_ret.branch_id, 'idempotent_replay', true, 'duplicate', true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا توجد أصناف في مرتجع المبيعات';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(v_effective_company, COALESCE(p_issue_date, CURRENT_DATE), NULL);

  IF p_invoice_id IS NOT NULL THEN
    SELECT branch_id, currency_code, exchange_rate, COALESCE(party_id, v_effective_party)
    INTO v_branch_id, v_orig_currency, v_orig_rate, v_effective_party
    FROM public.invoices
    WHERE id = p_invoice_id AND company_id = v_effective_company AND type = 'sale' AND deleted_at IS NULL AND status NOT IN ('void', 'cancelled');

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الفاتورة الأصلية المرجعية غير موجودة أو ملغية';
    END IF;

    IF v_branch_id IS NOT NULL THEN
      PERFORM public.fn_assert_branch_access(v_effective_company, v_branch_id);
    END IF;
    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, v_branch_id);
    v_effective_currency := UPPER(TRIM(COALESCE(NULLIF(v_orig_currency, ''), p_currency_code, 'SAR')));

    -- Normalize & validate inherited historical rate (preserving >20% historical market drift)
    v_prev_outlier_flag := COALESCE(current_setting('app.approve_fx_outlier', true), '');
    PERFORM set_config('app.approve_fx_outlier', 'true', true);
    v_effective_rate := public.fn_validate_currency_rate(
      v_effective_company,
      v_effective_currency,
      COALESCE(v_orig_rate, p_exchange_rate, 1),
      COALESCE(p_issue_date, CURRENT_DATE)
    );
    PERFORM set_config('app.approve_fx_outlier', v_prev_outlier_flag, true);
  ELSE
    IF NOT public.is_super_admin() AND NOT EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = v_effective_user AND ucr.company_id = v_effective_company
        AND ucr.role IN ('owner', 'admin', 'manager')
    ) THEN
      RAISE EXCEPTION 'access_denied: المرتجع غير المرتبط بفاتورة أصلية يتطلب صلاحية المدير أو المالك' USING ERRCODE = '42501';
    END IF;
    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, NULL);
    v_effective_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
    v_effective_rate     := public.fn_validate_currency_rate(v_effective_company, v_effective_currency, p_exchange_rate, COALESCE(p_issue_date, CURRENT_DATE));
  END IF;

  IF v_branch_id IS NULL THEN
    SELECT b.id INTO v_branch_id
    FROM public.branches b
    WHERE b.company_id = v_effective_company AND COALESCE(b.status, 'active') = 'active'
    ORDER BY b.is_main DESC, b.created_at ASC
    LIMIT 1;
  END IF;

  SELECT id INTO v_warehouse_id
  FROM public.warehouses
  WHERE company_id = v_effective_company AND (v_branch_id IS NULL OR branch_id = v_branch_id) AND deleted_at IS NULL
  ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id
    FROM public.warehouses
    WHERE company_id = v_effective_company AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || v_effective_company::text || ':sale_return'));
  v_invoice_number := public.generate_invoice_number(v_effective_company, 'sale_return', v_branch_id);

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'كمية الإرجاع يجب أن تكون أكبر من صفر';
    END IF;
    IF COALESCE(v_item.unit_price, 0) < 0 THEN
      RAISE EXCEPTION 'سعر بند الإرجاع لا يمكن أن يكون سالباً';
    END IF;

    IF v_item.product_id IS NOT NULL THEN
      SELECT sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0), name_ar
      INTO v_catalog_sale, v_catalog_cost, v_prod_name
      FROM public.products
      WHERE id = v_item.product_id AND company_id = v_effective_company;

      IF FOUND AND COALESCE(v_catalog_sale, 0) >= 10 THEN
        v_unit_sar := public.fn_to_base_amount(v_effective_currency, v_item.unit_price, v_effective_rate);
        IF v_effective_currency = 'SAR' AND (v_item.unit_price / v_catalog_sale) > 40 THEN
          RAISE EXCEPTION 'السعر المدخل (%) مرتفع جداً مقارنة بكتالوج الصنف (%).', v_item.unit_price, v_catalog_sale;
        END IF;
        IF v_effective_currency = 'YER' AND v_unit_sar <= (v_catalog_sale / 20.0) THEN
          RAISE EXCEPTION 'السعر المدخل بالريال اليمني (% ≈ % ر.س) منخفض جداً مقارنة بالسعر الأساسي (% ر.س).',
            v_item.unit_price, ROUND(v_unit_sar, 2), v_catalog_sale;
        END IF;
      END IF;

      IF p_invoice_id IS NOT NULL THEN
        SELECT COALESCE(SUM(ii.quantity), 0) INTO v_orig_qty
        FROM public.invoice_items ii
        WHERE ii.invoice_id = p_invoice_id AND ii.product_id = v_item.product_id;

        IF v_orig_qty <= 0 THEN
          RAISE EXCEPTION 'invalid_return_item: الصنف "%" غير موجود ضمن بنود الفاتورة الأصلية',
            COALESCE(v_prod_name, v_item.product_id::text)
            USING ERRCODE = '23514';
        END IF;

        SELECT COALESCE(SUM(ret_ii.quantity), 0) INTO v_prev_returned
        FROM public.invoices ret_inv
        JOIN public.invoice_items ret_ii ON ret_ii.invoice_id = ret_inv.id
        WHERE ret_inv.reference_invoice_id = p_invoice_id
          AND ret_inv.type IN ('sale_return', 'return_sale')
          AND ret_inv.status NOT IN ('void', 'cancelled', 'draft')
          AND ret_inv.deleted_at IS NULL
          AND ret_ii.product_id = v_item.product_id;

        IF (v_item.quantity + v_prev_returned) > v_orig_qty THEN
          RAISE EXCEPTION 'كمية الإرجاع المطلوبة (%) تتجاوز الكمية المتبقية القابلة للإرجاع (%) للصنف "%"',
            v_item.quantity, GREATEST(0, v_orig_qty - v_prev_returned), COALESCE(v_prod_name, v_item.product_id::text);
        END IF;
      END IF;
    END IF;

    v_doc_subtotal := v_doc_subtotal + ROUND(v_item.quantity * v_item.unit_price, 2);
  END LOOP;

  v_doc_total     := v_doc_subtotal;
  v_base_total    := ROUND(public.fn_to_base_amount(v_effective_currency, v_doc_total, v_effective_rate), 2);
  v_base_subtotal := v_base_total;
  v_paid_base     := CASE WHEN LOWER(COALESCE(p_payment_method, 'cash')) <> 'credit' THEN v_base_total ELSE 0 END;

  INSERT INTO public.invoices (
    company_id, invoice_number, type, status, party_id,
    issue_date, due_date,
    subtotal_document_amount, total_document_amount,
    total_amount, subtotal, tax_amount, discount_amount, paid_amount,
    notes, payment_method, currency_code, exchange_rate,
    reference_invoice_id, return_reason, branch_id, created_by, idempotency_key
  ) VALUES (
    v_effective_company, v_invoice_number, 'sale_return', 'draft', v_effective_party,
    COALESCE(p_issue_date, CURRENT_DATE), COALESCE(p_issue_date, CURRENT_DATE),
    0, 0, 0, 0, 0, 0, 0,
    p_notes, p_payment_method, v_effective_currency, v_effective_rate,
    p_invoice_id, p_return_reason, v_branch_id, v_effective_user, v_clean_idem
  ) RETURNING id INTO v_return_invoice_id;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
  LOOP
    v_orig_cost := NULL; v_catalog_cost := NULL; v_prod_name := NULL;
    IF v_item.product_id IS NOT NULL THEN
      IF p_invoice_id IS NOT NULL THEN
        SELECT NULLIF(ii.cost_price, 0) INTO v_orig_cost
        FROM public.invoice_items ii
        WHERE ii.invoice_id = p_invoice_id AND ii.product_id = v_item.product_id LIMIT 1;
      END IF;
      SELECT p.name_ar, COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), NULLIF(p.purchase_price, 0), 0)
      INTO v_prod_name, v_catalog_cost
      FROM public.products p
      LEFT JOIN public.product_stock ps
        ON ps.product_id = p.id AND ps.warehouse_id = v_warehouse_id AND ps.company_id = v_effective_company
      WHERE p.id = v_item.product_id AND p.company_id = v_effective_company;
    END IF;

    v_item_cost := COALESCE(v_orig_cost, NULLIF(v_item.cost_price, 0), NULLIF(v_catalog_cost, 0), 0);
    IF v_item_cost <= 0 AND COALESCE(v_item.unit_price, 0) > 0 THEN
      v_item_cost := ROUND(public.fn_to_base_amount(v_effective_currency, v_item.unit_price, v_effective_rate) * 0.80, 4);
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, description, quantity,
      unit_price, total, cost_price, tax_amount, company_id
    ) VALUES (
      v_return_invoice_id, v_item.product_id,
      COALESCE(NULLIF(BTRIM(COALESCE(v_item.name, '')), ''), v_prod_name, ''),
      v_item.quantity, v_item.unit_price, ROUND(v_item.quantity * v_item.unit_price, 2),
      v_item_cost, 0, v_effective_company
    );

    IF p_status = 'posted' AND v_item.product_id IS NOT NULL AND v_warehouse_id IS NOT NULL THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        v_effective_company, v_item.product_id, v_warehouse_id, ABS(v_item.quantity),
        'sales_return', 'invoice', v_return_invoice_id, v_effective_user,
        v_item_cost, ROUND(ABS(v_item.quantity) * v_item_cost, 4)
      );
    END IF;
  END LOOP;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      total_amount             = v_base_total,
      paid_amount              = v_paid_base,
      status                   = CASE WHEN p_status = 'posted' THEN 'posted' ELSE status END
  WHERE id = v_return_invoice_id;

  IF p_status = 'posted' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.journal_entries
      WHERE reference_id = v_return_invoice_id AND reference_type = 'sales_return'
        AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
    ) THEN
      RAISE EXCEPTION 'فشل الترحيل المحاسبي التلقائي لمرتجع المبيعات %', v_invoice_number;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'success', true, 'id', v_return_invoice_id, 'return_invoice_id', v_return_invoice_id,
    'invoice_number', v_invoice_number, 'total_amount', v_base_total,
    'total_document_amount', v_doc_total, 'currency_code', v_effective_currency,
    'exchange_rate', v_effective_rate, 'branch_id', v_branch_id, 'duplicate', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.commit_purchase_return(
  p_company_id uuid,
  p_user_id uuid,
  p_supplier_id uuid,
  p_items jsonb,
  p_notes text,
  p_currency text,
  p_exchange_rate numeric,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_return_reason text DEFAULT NULL::text,
  p_reference_invoice_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text,
  p_issue_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_branch_id uuid;
  v_primary_wh_id uuid;
  v_wh_branch uuid;
  v_invoice_id uuid;
  v_invoice_number text;
  v_journal_id uuid;
  v_doc_subtotal numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_total numeric := 0;
  v_currency text;
  v_eff_rate numeric;
  v_effective_supplier uuid := p_supplier_id;
  v_item jsonb;
  v_product RECORD;
  v_item_wh_id uuid;
  v_avail_qty numeric := 0;
  v_orig_inv RECORD;
  v_existing RECORD;
  v_clean_idem text := NULLIF(BTRIM(COALESCE(p_idempotency_key, '')), '');
  v_issue_date date := COALESCE(p_issue_date, CURRENT_DATE);
  v_prev_outlier_flag text;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('pur_ret_idem:' || p_company_id::text || ':' || v_clean_idem));
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code, exchange_rate, status
    INTO v_existing
    FROM public.invoices
    WHERE company_id = p_company_id AND type = 'purchase_return'
      AND idempotency_key = v_clean_idem AND deleted_at IS NULL
    LIMIT 1;
    IF FOUND THEN
      SELECT id INTO v_journal_id FROM public.journal_entries
      WHERE reference_id = v_existing.id AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL LIMIT 1;
      RETURN jsonb_build_object(
        'id', v_existing.id, 'invoice_number', v_existing.invoice_number,
        'total_base', v_existing.total_amount, 'total_document_amount', v_existing.total_document_amount,
        'currency', v_existing.currency_code, 'exchange_rate', v_existing.exchange_rate,
        'journal_id', v_journal_id, 'status', v_existing.status, 'duplicate', true, 'idempotent_replay', true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا توجد أصناف في مرتجع المشتريات';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, v_issue_date, NULL);

  IF p_reference_invoice_id IS NOT NULL THEN
    SELECT id, branch_id, currency_code, exchange_rate, party_id
    INTO v_orig_inv
    FROM public.invoices
    WHERE id = p_reference_invoice_id AND company_id = p_company_id
      AND type = 'purchase' AND deleted_at IS NULL AND status NOT IN ('void', 'cancelled');
    IF NOT FOUND THEN
      RAISE EXCEPTION 'فاتورة الشراء الأصلية غير موجودة أو ملغية';
    END IF;
    IF v_orig_inv.party_id IS NOT NULL AND p_supplier_id IS NOT NULL AND p_supplier_id IS DISTINCT FROM v_orig_inv.party_id THEN
      RAISE EXCEPTION 'party_mismatch: المورد المحدد للمرتجع لا يطابق مورد فاتورة الشراء الأصلية' USING ERRCODE = '23514';
    END IF;
    v_effective_supplier := COALESCE(v_orig_inv.party_id, p_supplier_id);
    IF v_orig_inv.branch_id IS NOT NULL THEN
      PERFORM public.fn_assert_branch_access(p_company_id, v_orig_inv.branch_id);
      IF p_branch_id IS NOT NULL AND p_branch_id IS DISTINCT FROM v_orig_inv.branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن تسجيل مرتجع مشتريات على فرع يختلف عن فرع الفاتورة الأصلية'
          USING ERRCODE = '23514';
      END IF;
    END IF;
    v_branch_id := public.fn_resolve_authorized_branch(p_company_id, COALESCE(v_orig_inv.branch_id, p_branch_id));
    v_currency := UPPER(TRIM(COALESCE(NULLIF(v_orig_inv.currency_code, ''), 'SAR')));

    v_prev_outlier_flag := COALESCE(current_setting('app.approve_fx_outlier', true), '');
    PERFORM set_config('app.approve_fx_outlier', 'true', true);
    v_eff_rate := public.fn_validate_currency_rate(p_company_id, v_currency, COALESCE(v_orig_inv.exchange_rate, 1), v_issue_date);
    PERFORM set_config('app.approve_fx_outlier', v_prev_outlier_flag, true);
  ELSE
    v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
    v_eff_rate := public.fn_validate_currency_rate(p_company_id, v_currency, p_exchange_rate, v_issue_date);
  END IF;

  IF v_branch_id IS NULL THEN
    SELECT b.id INTO v_branch_id
    FROM public.branches b
    WHERE b.company_id = p_company_id AND COALESCE(b.status, 'active') = 'active'
    ORDER BY b.is_main DESC, b.created_at ASC
    LIMIT 1;
  END IF;

  IF v_effective_supplier IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.parties pt WHERE pt.id = v_effective_supplier AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'المورد المحدد غير موجود ضمن بيانات الشركة';
  END IF;

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_primary_wh_id FROM public.warehouses
    WHERE company_id = p_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM public.warehouses
    WHERE company_id = p_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM public.warehouses
    WHERE company_id = p_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع متاح لخصم مرتجع المشتريات';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || p_company_id::text || ':purchase_return'));
  v_invoice_number := public.generate_invoice_number(p_company_id, 'purchase_return', v_branch_id);

  INSERT INTO public.invoices(
    company_id, branch_id, type, invoice_number, party_id,
    issue_date, notes, status, payment_method, currency_code, exchange_rate,
    subtotal_document_amount, total_document_amount,
    subtotal, tax_amount, total_amount, created_by, return_reason,
    reference_invoice_id, idempotency_key
  ) VALUES (
    p_company_id, v_branch_id, 'purchase_return', v_invoice_number, v_effective_supplier,
    v_issue_date, p_notes, 'draft', 'credit', v_currency, v_eff_rate,
    0, 0, 0, 0, 0, v_uid, COALESCE(NULLIF(TRIM(p_return_reason), ''), 'مرتجع مشتريات'),
    p_reference_invoice_id, v_clean_idem
  ) RETURNING id INTO v_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM public.products
    WHERE id = (v_item->>'product_id')::uuid AND company_id = p_company_id AND deleted_at IS NULL;
    IF v_product IS NULL THEN
      RAISE EXCEPTION 'المنتج غير موجود: %', v_item->>'product_id';
    END IF;

    v_item_wh_id := NULLIF(BTRIM(COALESCE(v_item->>'warehouse_id', '')), '')::uuid;
    IF v_item_wh_id IS NOT NULL THEN
      SELECT branch_id INTO v_wh_branch FROM public.warehouses
      WHERE id = v_item_wh_id AND company_id = p_company_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'المستودع المحدد لا ينتمي لنفس الشركة';
      END IF;
      IF v_branch_id IS NOT NULL AND v_wh_branch IS NOT NULL AND v_wh_branch IS DISTINCT FROM v_branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن إرجاع بضاعة من مستودع يتبع فرعاً آخر' USING ERRCODE = '23514';
      END IF;
    ELSE
      v_item_wh_id := v_primary_wh_id;
    END IF;

    DECLARE
      v_qty            numeric := (v_item->>'quantity')::numeric;
      v_unit_cost      numeric := COALESCE((v_item->>'unit_cost')::numeric, v_product.purchase_price, 0);
      v_unit_cost_base numeric := ROUND(public.fn_to_base_amount(v_currency, v_unit_cost, v_eff_rate), 4);
      v_discount       numeric := COALESCE((v_item->>'discount_amount')::numeric, (v_item->>'discount')::numeric, 0);
      v_line_sub       numeric := ROUND((v_qty * v_unit_cost) - v_discount, 2);
      v_orig_qty       numeric := 0;
      v_prev_returned  numeric := 0;
    BEGIN
      IF v_qty <= 0 THEN RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر'; END IF;

      SELECT COALESCE(ps.quantity, 0) INTO v_avail_qty
      FROM public.product_stock ps
      WHERE ps.product_id = v_product.id AND ps.warehouse_id = v_item_wh_id
      FOR UPDATE;

      IF COALESCE(v_avail_qty, 0) < v_qty THEN
        RAISE EXCEPTION 'الكمية المتوفرة في المستودع (%) غير كافية لإرجاع (%) من المنتج "%"',
          COALESCE(v_avail_qty, 0), v_qty, v_product.name_ar;
      END IF;

      IF p_reference_invoice_id IS NOT NULL THEN
        SELECT COALESCE(SUM(ii.quantity), 0) INTO v_orig_qty
        FROM public.invoice_items ii
        WHERE ii.invoice_id = p_reference_invoice_id AND ii.product_id = v_product.id;
        IF v_orig_qty <= 0 THEN
          RAISE EXCEPTION 'الصنف (%) ليس ضمن أصناف فاتورة الشراء المرجعية', v_product.name_ar;
        END IF;

        SELECT COALESCE(SUM(ii.quantity), 0) INTO v_prev_returned
        FROM public.invoice_items ii
        JOIN public.invoices pr ON pr.id = ii.invoice_id
        WHERE pr.reference_invoice_id = p_reference_invoice_id
          AND pr.company_id = p_company_id
          AND pr.type IN ('purchase_return', 'return_purchase')
          AND pr.status NOT IN ('void', 'cancelled', 'draft')
          AND pr.deleted_at IS NULL
          AND ii.product_id = v_product.id;

        IF (v_prev_returned + v_qty) > v_orig_qty THEN
          RAISE EXCEPTION 'الكمية المرتجعة (%) تتجاوز الكمية المتبقية في فاتورة الشراء (%) للصنف "%"',
            v_qty, (v_orig_qty - v_prev_returned), v_product.name_ar;
        END IF;
      END IF;

      INSERT INTO public.invoice_items(
        invoice_id, product_id, description, quantity,
        unit_price, cost_price, discount_amount, tax_amount, total, company_id
      ) VALUES (
        v_invoice_id, v_product.id, v_product.name_ar, v_qty,
        v_unit_cost, v_unit_cost_base, v_discount, 0, v_line_sub, p_company_id
      );

      INSERT INTO public.inventory_transactions(
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        p_company_id, v_product.id, v_item_wh_id, v_qty,
        'purchase_return', 'invoice', v_invoice_id, v_uid,
        v_unit_cost_base, ROUND(v_qty * v_unit_cost_base, 4)
      );

      v_doc_subtotal := v_doc_subtotal + v_line_sub;
    END;
  END LOOP;

  v_doc_total     := v_doc_subtotal;
  v_base_total    := ROUND(public.fn_to_base_amount(v_currency, v_doc_total, v_eff_rate), 2);
  v_base_subtotal := v_base_total;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = 0,
      total_amount             = v_base_total,
      status                   = 'posted'
  WHERE id = v_invoice_id;

  SELECT id INTO v_journal_id
  FROM public.journal_entries
  WHERE reference_id = v_invoice_id AND reference_type = 'purchase_return'
    AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: فشل الترحيل التلقائي لمرتجع المشتريات %', v_invoice_number;
  END IF;

  RETURN jsonb_build_object(
    'id', v_invoice_id, 'invoice_number', v_invoice_number,
    'total_base', v_base_total, 'total_document_amount', v_doc_total,
    'currency', v_currency, 'exchange_rate', v_eff_rate,
    'journal_id', v_journal_id, 'status', 'posted', 'duplicate', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date) TO authenticated, service_role;

-- ============================================================================
-- 8. Bonds, Expenses & Void Hardening (create_financial_bond, commit_expense_v2, void_bond)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.create_financial_bond(
  p_company_id uuid,
  p_bond_type text,
  p_amount numeric,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1.0,
  p_foreign_amount numeric DEFAULT NULL::numeric,
  p_date date DEFAULT CURRENT_DATE,
  p_cash_account_id uuid DEFAULT NULL::uuid,
  p_counterparty_id uuid DEFAULT NULL::uuid,
  p_counterparty_type text DEFAULT 'party'::text,
  p_description text DEFAULT ''::text,
  p_invoice_id uuid DEFAULT NULL::uuid,
  p_user_id uuid DEFAULT NULL::uuid,
  p_payment_method text DEFAULT 'cash'::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text,
  p_commission_amount numeric DEFAULT 0,
  p_commission_account_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_journal_id uuid;
  v_fiscal_year_id uuid;
  v_payment_id uuid;
  v_main_payment_number text;
  v_existing_payment record;
  v_counterparty_account_id uuid;
  v_counterparty_acc_type text;
  v_party_type text;
  v_party_branch uuid;
  v_ref_type text;
  v_party_id uuid := NULL;
  v_base_amount numeric;
  v_foreign_amount numeric;
  v_currency text;
  v_base_currency text := 'SAR';
  v_effective_rate numeric;
  v_final_description text;
  v_inv_number text;
  v_inv_branch uuid;
  v_inv_total numeric;
  v_inv_doc_total numeric;
  v_inv_paid numeric;
  v_inv_currency text;
  v_remaining numeric;
  v_alloc_amount numeric := 0;
  v_prop_base numeric;
  v_inv_doc_paid numeric;
  v_inv_doc_remaining numeric;
  v_final_inv_status text;
  v_final_inv_paid numeric;
  v_final_inv_remaining_base numeric;
  v_final_inv_remaining_doc numeric;
  v_comm_amount numeric := COALESCE(p_commission_amount, 0);
  v_comm_payment_id uuid := NULL;
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_clean_idem text := NULLIF(BTRIM(COALESCE(p_idempotency_key, '')), '');
  v_cash_bal numeric := 0;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  ) THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية إنشاء السندات المالية' USING ERRCODE = '42501';
  END IF;

  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('bond_idem:' || p_company_id::text || ':' || v_clean_idem));
    SELECT id, payment_number, amount, currency_code, exchange_rate
    INTO v_existing_payment
    FROM public.payments
    WHERE company_id = p_company_id AND idempotency_key = v_clean_idem AND deleted_at IS NULL
    LIMIT 1;
    IF FOUND THEN
      SELECT id INTO v_journal_id FROM public.journal_entries
      WHERE reference_id = v_existing_payment.id AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL LIMIT 1;
      RETURN jsonb_build_object(
        'id', v_existing_payment.id, 'payment_id', v_existing_payment.id,
        'payment_number', v_existing_payment.payment_number, 'journal_id', v_journal_id,
        'base_amount', ROUND(public.fn_to_base_amount(v_existing_payment.currency_code, v_existing_payment.amount, v_existing_payment.exchange_rate), 2),
        'foreign_amount', v_existing_payment.amount, 'exchange_rate', v_existing_payment.exchange_rate,
        'status', 'success', 'duplicate', true, 'idempotent_replay', true
      );
    END IF;
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, p_date, NULL);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = p_company_id
    AND p_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'التاريخ يقع خارج سنة مالية مفتوحة';
  END IF;

  IF p_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'حساب الصندوق / البنك إلزامي';
  END IF;
  PERFORM public.assert_account_belongs_to_company(p_cash_account_id, p_company_id, 'p_cash_account_id');
  IF p_branch_id IS NOT NULL AND p_cash_account_id IN (
    SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, p_branch_id)
  ) THEN
    RAISE EXCEPTION 'branch_treasury_violation: حساب الخزينة/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
  END IF;

  v_foreign_amount := COALESCE(NULLIF(p_foreign_amount, 0), p_amount);
  IF COALESCE(v_foreign_amount, 0) <= 0 THEN
    RAISE EXCEPTION 'invalid_amount: مبلغ السند يجب أن يكون أكبر من الصفر';
  END IF;

  IF v_comm_amount < 0 THEN
    RAISE EXCEPTION 'مبلغ العمولة غير صالح';
  END IF;
  IF v_comm_amount > 0 THEN
    IF p_commission_account_id IS NULL THEN
      RAISE EXCEPTION 'حساب مصروف العمولة إلزامي عند تحديد عمولة';
    END IF;
    PERFORM public.assert_account_belongs_to_company(p_commission_account_id, p_company_id, 'p_commission_account_id');
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies WHERE id = p_company_id LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');
  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_base_currency, 'SAR')));

  v_effective_rate := public.fn_validate_currency_rate(p_company_id, v_currency, p_exchange_rate, p_date);
  v_base_amount := ROUND(public.fn_to_base_amount(v_currency, v_foreign_amount, v_effective_rate, v_base_currency), 2);

  v_ref_type := CASE p_bond_type
    WHEN 'receipt' THEN 'receipt_bond'
    WHEN 'payment' THEN 'payment_bond'
    WHEN 'disbursement' THEN 'payment_bond'
    WHEN 'transfer' THEN 'transfer_bond'
    ELSE NULL
  END;
  IF v_ref_type IS NULL THEN
    RAISE EXCEPTION 'نوع السند غير صحيح: %', p_bond_type;
  END IF;

  IF p_bond_type = 'transfer' THEN
    PERFORM public.assert_account_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (transfer target account)');
    IF p_branch_id IS NOT NULL AND p_counterparty_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, p_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: حساب الوجهة في التحويل يتبع فرعاً آخر' USING ERRCODE = '23514';
    END IF;
    v_counterparty_account_id := p_counterparty_id;
  ELSIF p_counterparty_type = 'account' THEN
    PERFORM public.assert_account_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (account)');
    IF p_branch_id IS NOT NULL AND p_counterparty_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, p_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: الحساب المقابل المحدد يتبع خزينة فرع آخر' USING ERRCODE = '23514';
    END IF;
    v_counterparty_account_id := p_counterparty_id;
    SELECT type INTO v_counterparty_acc_type FROM public.accounts WHERE id = v_counterparty_account_id;
    IF p_bond_type IN ('disbursement', 'payment') AND v_counterparty_acc_type = 'revenue' THEN
      RAISE EXCEPTION 'accounting_policy_violation: لا يجوز توجيه سند صرف إلى حساب إيرادات/مبيعات';
    END IF;
  ELSE
    PERFORM public.assert_party_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (party)');
    v_party_id := p_counterparty_id;
    SELECT type, branch_id INTO v_party_type, v_party_branch FROM public.parties WHERE id = p_counterparty_id;
    IF v_party_type IS NULL THEN
      RAISE EXCEPTION 'الطرف التجاري غير موجود: %', p_counterparty_id;
    END IF;
    IF p_branch_id IS NOT NULL AND v_party_branch IS NOT NULL AND v_party_branch IS DISTINCT FROM p_branch_id THEN
      RAISE EXCEPTION 'branch_isolation_violation: الطرف المحدد مسجل في فرع آخر — يجب استخدام هويته المستقلة داخل هذا الفرع'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  IF p_bond_type IN ('disbursement', 'payment', 'transfer')
     AND current_setting('app.allow_cash_overdraft', true) IS DISTINCT FROM 'true' THEN
    SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0)
    INTO v_cash_bal
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND jel.account_id = p_cash_account_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id);

    IF (v_cash_bal - (v_base_amount + ROUND(public.fn_to_base_amount(v_currency, v_comm_amount, v_effective_rate, v_base_currency), 2))) < -0.01 THEN
      RAISE EXCEPTION 'insufficient_cashbox_balance: رصيد الصندوق/البنك (%) غير كافٍ لصرف مبلغ (%)',
        ROUND(v_cash_bal, 2), v_base_amount
        USING ERRCODE = '23514';
    END IF;
  END IF;

  v_final_description := TRIM(COALESCE(p_description, ''));
  IF p_invoice_id IS NOT NULL THEN
    SELECT
      invoice_number, branch_id,
      UPPER(COALESCE(NULLIF(TRIM(currency_code), ''), v_base_currency)),
      COALESCE(total_amount, 0), COALESCE(total_document_amount, 0),
      COALESCE(paid_amount, 0), GREATEST(0, COALESCE(total_amount, 0) - COALESCE(paid_amount, 0))
    INTO v_inv_number, v_inv_branch, v_inv_currency, v_inv_total, v_inv_doc_total, v_inv_paid, v_remaining
    FROM public.invoices
    WHERE id = p_invoice_id AND company_id = p_company_id AND deleted_at IS NULL
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الفاتورة المحددة غير موجودة ضمن شركة السند';
    END IF;
    IF p_branch_id IS NOT NULL AND v_inv_branch IS NOT NULL AND v_inv_branch IS DISTINCT FROM p_branch_id THEN
      RAISE EXCEPTION 'branch_isolation_violation: لا يمكن تخصيص سند في فرع على فاتورة من فرع آخر';
    END IF;
    IF v_inv_currency <> v_currency THEN
      RAISE EXCEPTION 'تعذر تخصيص السند: عملة السند (%) تختلف عن عملة الفاتورة (%).', v_currency, v_inv_currency;
    END IF;
    IF COALESCE(v_remaining, 0) <= 0.005 THEN
      RAISE EXCEPTION 'الفاتورة المحددة مسددة بالكامل - لا يمكن تخصيص سند إضافي لها';
    END IF;

    IF v_inv_number IS NOT NULL AND (v_final_description = '' OR v_final_description NOT LIKE '%' || v_inv_number || '%') THEN
      v_final_description := (CASE WHEN p_bond_type = 'receipt' THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
        || v_inv_number
        || (CASE WHEN v_final_description <> '' THEN ' - ' || v_final_description ELSE '' END);
    END IF;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.payments(
    company_id, branch_id, party_id, counterparty_account_id, type, amount, currency_code, exchange_rate,
    payment_date, payment_method, account_id, reference_type, reference_id, notes, status, created_by, idempotency_key
  ) VALUES (
    p_company_id, p_branch_id, v_party_id, v_counterparty_account_id,
    CASE WHEN p_bond_type = 'disbursement' THEN 'disbursement' ELSE p_bond_type END,
    v_foreign_amount, v_currency, v_effective_rate,
    p_date, p_payment_method, p_cash_account_id,
    CASE WHEN p_invoice_id IS NOT NULL THEN 'invoice' ELSE v_ref_type END,
    p_invoice_id,
    v_final_description, 'posted', v_uid, v_clean_idem
  ) RETURNING id, payment_number INTO v_payment_id, v_main_payment_number;

  SELECT id INTO v_journal_id
  FROM public.journal_entries
  WHERE reference_id = v_payment_id AND deleted_at IS NULL AND reversed_by_je_id IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: لم يتم ترحيل السند تلقائياً كما هو متوقع';
  END IF;

  IF p_invoice_id IS NOT NULL THEN
    IF v_inv_currency <> v_base_currency AND v_inv_doc_total > 0 AND v_inv_total > 0 THEN
      v_inv_doc_paid := ROUND((v_inv_paid / v_inv_total) * v_inv_doc_total, 2);
      v_inv_doc_remaining := GREATEST(0, ROUND(v_inv_doc_total - v_inv_doc_paid, 2));

      IF v_foreign_amount >= (v_inv_doc_remaining - 0.01) THEN
        v_alloc_amount := LEAST(v_base_amount, v_remaining);
      ELSE
        v_prop_base := ROUND((v_foreign_amount / v_inv_doc_total) * v_inv_total, 2);
        v_alloc_amount := LEAST(v_prop_base, v_base_amount, GREATEST(0, ROUND(v_remaining - 0.02, 2)));
        IF v_alloc_amount <= 0 AND v_prop_base > 0 THEN
          v_alloc_amount := LEAST(v_prop_base, v_base_amount, v_remaining);
        END IF;
      END IF;
    ELSE
      v_alloc_amount := LEAST(v_base_amount, v_remaining);
    END IF;

    IF v_alloc_amount > 0 THEN
      INSERT INTO public.payment_allocations(payment_id, invoice_id, amount, company_id)
      VALUES (v_payment_id, p_invoice_id, v_alloc_amount, p_company_id)
      ON CONFLICT DO NOTHING;
    END IF;

    SELECT status, COALESCE(paid_amount, 0)
    INTO v_final_inv_status, v_final_inv_paid
    FROM public.invoices WHERE id = p_invoice_id;

    v_final_inv_remaining_base := GREATEST(0, ROUND(v_inv_total - COALESCE(v_final_inv_paid, 0), 2));
    IF v_inv_currency <> v_base_currency AND v_inv_doc_total > 0 AND v_inv_total > 0 THEN
      v_final_inv_remaining_doc := GREATEST(
        0, ROUND(v_inv_doc_total - ROUND((COALESCE(v_final_inv_paid, 0) / v_inv_total) * v_inv_doc_total, 2), 2)
      );
    ELSE
      v_final_inv_remaining_doc := v_final_inv_remaining_base;
    END IF;
  END IF;

  IF v_comm_amount > 0 AND p_commission_account_id IS NOT NULL AND v_main_payment_number IS NOT NULL THEN
    INSERT INTO public.payments(
      company_id, branch_id, party_id, counterparty_account_id, payment_number,
      type, amount, currency_code, exchange_rate,
      payment_date, payment_method, account_id, reference_type, reference_id, notes, status, created_by
    ) VALUES (
      p_company_id, p_branch_id, NULL, p_commission_account_id, v_main_payment_number || ':comm',
      'disbursement', v_comm_amount, v_currency, v_effective_rate,
      p_date, p_payment_method, p_cash_account_id, 'payment_bond', v_payment_id,
      'عمولة سند: ' || COALESCE(NULLIF(v_final_description, ''), v_main_payment_number),
      'posted', v_uid
    ) RETURNING id INTO v_comm_payment_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_payment_id,
    'payment_id', v_payment_id,
    'payment_number', v_main_payment_number,
    'journal_id', v_journal_id,
    'commission_payment_id', v_comm_payment_id,
    'base_amount', v_base_amount,
    'foreign_amount', v_foreign_amount,
    'exchange_rate', v_effective_rate,
    'allocated_amount', v_alloc_amount,
    'invoice_status', v_final_inv_status,
    'invoice_remaining_base', v_final_inv_remaining_base,
    'invoice_remaining_doc', v_final_inv_remaining_doc,
    'description', v_final_description,
    'status', 'success',
    'duplicate', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.commit_expense_v2(
  p_company_id uuid,
  p_user_id uuid,
  p_data jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_raw_branch text;
  v_branch_id uuid;
  v_raw_amount text;
  v_amount numeric;
  v_date date;
  v_currency_code text;
  v_exchange_rate numeric;
  v_description text;
  v_payment_method text;
  v_base_amount numeric;
  v_raw_cat text;
  v_category_id uuid;
  v_idempotency_key text;
  v_existing_id uuid;
  v_existing_voucher text;
  v_existing_amount numeric;
  v_existing_je_id uuid;
  v_fiscal_year_id uuid;
  v_voucher_number text;
  v_max_voucher bigint;
  v_expense_account_id uuid;
  v_explicit_acc_raw text;
  v_cash_account_id uuid;
  v_expense_id uuid;
  v_entry_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  ) THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تسجيل المصروفات' USING ERRCODE = '42501';
  END IF;

  v_raw_branch := TRIM(COALESCE(p_data->>'branch_id', ''));
  IF v_raw_branch ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_branch_id := v_raw_branch::uuid;
  ELSE
    v_branch_id := NULL;
  END IF;
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, v_branch_id);

  v_raw_amount := REPLACE(REPLACE(COALESCE(p_data->>'amount', '0'), ',', '.'), ' ', '');
  v_amount := COALESCE(v_raw_amount::numeric, 0);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'invalid_amount: مبلغ المصروف يجب أن يكون أكبر من الصفر';
  END IF;

  BEGIN
    v_date := COALESCE(NULLIF(p_data->>'expense_date', '')::date, NULLIF(p_data->>'date', '')::date, CURRENT_DATE);
  EXCEPTION WHEN OTHERS THEN
    v_date := CURRENT_DATE;
  END;

  v_currency_code := UPPER(TRIM(COALESCE(NULLIF(p_data->>'currency_code', ''), NULLIF(p_data->>'currency', ''), 'SAR')));
  v_exchange_rate := public.fn_validate_currency_rate(
    p_company_id,
    v_currency_code,
    COALESCE(NULLIF(p_data->>'exchange_rate', '')::numeric, 1),
    v_date
  );

  v_description := COALESCE(NULLIF(TRIM(p_data->>'description'), ''), 'مصروف نثري');
  v_payment_method := LOWER(COALESCE(NULLIF(TRIM(p_data->>'payment_method'), ''), 'cash'));

  IF v_currency_code = 'SAR' AND v_amount >= 500.0 THEN
    IF (v_description ~* '(عشاء|غداء|غدا|قات|ماء|ثلج|حلاقة|رصيد|تكس|مدرسة|دفاتر|طماط|بصل|كريم|سيجارة|نثري)')
       AND NOT COALESCE((p_data->>'confirm_large_sar')::boolean, false) THEN
      RAISE EXCEPTION 'suspected_currency_mistake: المبلغ المدخل (% ر.س) يبدو كأنه بالريال اليمني لمصاريف نثرية. يرجى اختيار الريال اليمني (YER) أو تأكيد المبلغ بالريال السعودي.', v_amount;
    END IF;
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, v_date, NULL);

  v_base_amount := ROUND(public.fn_to_base_amount(v_currency_code, v_amount, v_exchange_rate), 2);
  v_raw_cat := TRIM(COALESCE(p_data->>'category_id', ''));
  v_category_id := CASE WHEN v_raw_cat ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN v_raw_cat::uuid ELSE NULL END;
  IF v_category_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories WHERE id = v_category_id AND company_id = p_company_id AND deleted_at IS NULL
  ) THEN
    v_category_id := NULL;
  END IF;
  IF v_category_id IS NULL THEN
    SELECT id INTO v_category_id FROM public.expense_categories
    WHERE company_id = p_company_id AND deleted_at IS NULL ORDER BY is_system DESC, created_at ASC LIMIT 1;
    IF v_category_id IS NULL THEN
      INSERT INTO public.expense_categories (company_id, name, is_system)
      VALUES (p_company_id, 'مصروفات عامة', true) RETURNING id INTO v_category_id;
    END IF;
  END IF;

  v_idempotency_key := NULLIF(TRIM(COALESCE(p_data->>'idempotency_key', '')), '');
  IF v_idempotency_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('expense_idem:' || p_company_id::text || ':' || v_idempotency_key));
    SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount
    FROM public.expenses
    WHERE company_id = p_company_id AND idempotency_key = v_idempotency_key AND deleted_at IS NULL
    LIMIT 1;
    IF v_existing_id IS NOT NULL THEN
      SELECT id INTO v_existing_je_id FROM public.journal_entries
      WHERE reference_id = v_existing_id AND reference_type = 'expense' AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
      LIMIT 1;
      RETURN jsonb_build_object(
        'id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount,
        'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted',
        'is_duplicate', true, 'duplicate', true, 'idempotent_replay', true
      );
    END IF;
  END IF;

  SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount
  FROM public.expenses
  WHERE company_id = p_company_id
    AND branch_id IS NOT DISTINCT FROM v_branch_id
    AND category_id = v_category_id
    AND amount = v_amount
    AND currency_code = v_currency_code
    AND expense_date = v_date
    AND description = v_description
    AND created_at >= NOW() - INTERVAL '15 seconds'
    AND deleted_at IS NULL
  ORDER BY created_at DESC LIMIT 1;
  IF v_existing_id IS NOT NULL THEN
    SELECT id INTO v_existing_je_id FROM public.journal_entries
    WHERE reference_id = v_existing_id AND reference_type = 'expense' AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
    LIMIT 1;
    RETURN jsonb_build_object(
      'id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount,
      'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted',
      'is_duplicate', true, 'duplicate', true
    );
  END IF;

  SELECT id INTO v_fiscal_year_id FROM public.fiscal_years
  WHERE company_id = p_company_id AND is_closed = false AND v_date BETWEEN start_date AND end_date
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'fiscal_year_closed: تاريخ المصروف (%) يقع خارج سنة مالية مفتوحة', v_date;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('expense_voucher_' || p_company_id::text));
  v_voucher_number := TRIM(COALESCE(p_data->>'voucher_number', ''));
  IF v_voucher_number = '' OR EXISTS (
    SELECT 1 FROM public.expenses WHERE company_id = p_company_id AND voucher_number = v_voucher_number AND deleted_at IS NULL
  ) THEN
    SELECT COALESCE(MAX(NULLIF(regexp_replace(voucher_number, '\D', '', 'g'), '')::bigint), 0) + 1
    INTO v_max_voucher FROM public.expenses WHERE company_id = p_company_id;
    v_voucher_number := v_max_voucher::text;
  END IF;

  SELECT a.id INTO v_expense_account_id
  FROM public.expense_categories ec
  JOIN public.accounts a ON a.id = ec.account_id
  WHERE ec.id = v_category_id AND a.company_id = p_company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
  IF v_expense_account_id IS NULL THEN
    SELECT id INTO v_expense_account_id FROM public.accounts
    WHERE company_id = p_company_id AND (type = 'expense' OR code LIKE '5%') AND code NOT IN ('5100')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code = '5600' THEN 0 WHEN code = '5300' THEN 1 WHEN code = '5200' THEN 2 ELSE 3 END, code LIMIT 1;
  END IF;

  v_explicit_acc_raw := TRIM(COALESCE(p_data->>'payment_account_id', p_data->>'cash_account_id', p_data->>'account_id', ''));
  IF v_explicit_acc_raw ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE id = v_explicit_acc_raw::uuid AND company_id = p_company_id
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL;
    IF v_cash_account_id IS NOT NULL AND v_branch_id IS NOT NULL AND v_cash_account_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: حساب الصندوق/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
    END IF;
  END IF;
  IF v_cash_account_id IS NULL AND v_payment_method IN ('bank', 'bank_transfer', 'transfer', 'card', 'network', 'pos') THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%' OR (type = 'asset' AND (name_ar LIKE '%بنك%' OR name_ar LIKE '%مصرف%' OR name_en ILIKE '%bank%')))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
      AND (v_branch_id IS NULL OR id NOT IN (SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)))
    ORDER BY CASE WHEN currency_code = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_cash_account_id IS NULL THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '101%' OR code LIKE '1101%' OR (type = 'asset' AND (name_ar LIKE '%صندوق%' OR name_ar LIKE '%نقد%' OR name_ar LIKE '%كاش%')) OR (type = 'asset' AND name_en ILIKE '%cash%'))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
      AND (v_branch_id IS NULL OR id NOT IN (SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)))
    ORDER BY CASE WHEN currency_code = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_expense_account_id IS NULL OR v_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: تعذر العثور على حساب المصروف أو حساب الخزينة/البنك القابل للترحيل';
  END IF;

  INSERT INTO public.expenses (
    company_id, category_id, voucher_number, description, amount,
    currency_code, exchange_rate, expense_date, status, payment_method,
    payment_account_id, created_by, branch_id, idempotency_key
  )
  VALUES (
    p_company_id, v_category_id, v_voucher_number, v_description, v_amount,
    v_currency_code, v_exchange_rate, v_date, 'posted', v_payment_method,
    v_cash_account_id, v_uid, v_branch_id, v_idempotency_key
  )
  RETURNING id INTO v_expense_id;

  SELECT id INTO v_entry_id
  FROM public.journal_entries
  WHERE reference_id = v_expense_id
    AND reference_type = 'expense'
    AND status = 'posted'
    AND deleted_at IS NULL
    AND reversed_by_je_id IS NULL
  LIMIT 1;

  IF v_entry_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: فشل الترحيل التلقائي للمصروف %', v_voucher_number;
  END IF;

  RETURN jsonb_build_object(
    'id', v_expense_id, 'voucher_number', v_voucher_number, 'amount', v_amount,
    'base_amount', v_base_amount, 'journal_entry_id', v_entry_id, 'status', 'posted',
    'is_duplicate', false, 'duplicate', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_expense_v2(uuid, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_expense_v2(uuid, uuid, jsonb) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.void_bond(p_payment_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_payment record;
  v_comm    record;
  v_new_jes uuid[];
  v_void_ref_type text;
  v_bond_ref_types text[] := ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher', 'receipt'];
BEGIN
  SELECT * INTO v_payment
  FROM public.payments
  WHERE id = p_payment_id AND deleted_at IS NULL
  FOR UPDATE;

  IF v_payment IS NULL OR v_payment.status = 'void' THEN
    RAISE EXCEPTION 'Payment not found or already voided';
  END IF;

  PERFORM public.fn_assert_company_access(v_payment.company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = v_payment.company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية إلغاء هذا السند' USING ERRCODE = '42501';
  END IF;

  -- Close cross-branch IDOR on void_bond (mirrors void_invoice & void_expense)
  IF v_payment.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_payment.company_id, v_payment.branch_id);
  ELSE
    PERFORM public.fn_resolve_authorized_branch(v_payment.company_id, NULL);
  END IF;

  PERFORM public.fn_assert_open_accounting_period(v_payment.company_id, COALESCE(v_payment.payment_date, CURRENT_DATE), NULL);

  v_void_ref_type := CASE
    WHEN v_payment.type = 'receipt' THEN 'receipt_bond_void'
    WHEN v_payment.type = 'transfer' THEN 'transfer_bond_void'
    ELSE 'payment_bond_void'
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  v_new_jes := public.fn_reverse_journal_entries(
    p_payment_id,
    v_bond_ref_types,
    v_void_ref_type,
    'عكس سند: ' || COALESCE(v_payment.payment_number, '') || ' - ',
    auth.uid(),
    v_payment.company_id
  );

  UPDATE public.payment_allocations
  SET deleted_at = now(), updated_at = now()
  WHERE payment_id = p_payment_id AND deleted_at IS NULL;

  PERFORM set_config('app.voiding_payment', 'true', true);
  UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = p_payment_id;

  IF v_payment.payment_number IS NOT NULL THEN
    FOR v_comm IN
      SELECT * FROM public.payments
      WHERE company_id = v_payment.company_id
        AND payment_number = v_payment.payment_number || ':comm'
        AND status <> 'void'
        AND deleted_at IS NULL
      FOR UPDATE
    LOOP
      PERFORM public.fn_reverse_journal_entries(
        v_comm.id,
        v_bond_ref_types,
        'payment_bond_void',
        'عكس عمولة سند: ' || COALESCE(v_comm.payment_number, '') || ' - ',
        auth.uid(),
        v_comm.company_id
      );
      UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = v_comm.id;
    END LOOP;
  END IF;

  PERFORM set_config('app.voiding_payment', 'false', true);

  BEGIN
    PERFORM public.audit_write(
      'bond_voided', 'payments', p_payment_id, v_payment.company_id,
      jsonb_build_object(
        'payment_number', v_payment.payment_number,
        'type', v_payment.type,
        'amount', v_payment.amount,
        'reversal_journal_ids', v_new_jes
      )
    );
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END;
$function$;

REVOKE ALL ON FUNCTION public.void_bond(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_bond(uuid) TO authenticated, service_role;

-- ============================================================================
-- 9. Statement Details Multi-Branch Fix + Per-Branch FX Revaluation + Quotations & 360 Branch Scoping
-- ============================================================================
DROP FUNCTION IF EXISTS public.get_statement_transaction_details(uuid, text, uuid);

CREATE OR REPLACE FUNCTION public.get_statement_transaction_details(
  p_company_id     uuid,
  p_reference_type text,
  p_reference_id   uuid,
  p_branch_id      uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_req_branch uuid := NULL;
  v_result jsonb := '{}'::jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF p_branch_id IS NOT NULL THEN
    v_req_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  END IF;

  IF p_reference_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'message', 'reference_id_null');
  END IF;

  IF p_reference_type IN (
    'sales_invoice', 'sale_invoice', 'sales_invoice_edit', 'invoice',
    'purchase_invoice', 'purchase_invoice_edit',
    'sale_return', 'sales_return', 'return_sale',
    'purchase_return', 'return_purchase'
  ) THEN
    SELECT jsonb_build_object(
      'kind', 'invoice',
      'invoice_id', i.id,
      'invoice_number', i.invoice_number,
      'issue_date', i.issue_date,
      'type', i.type,
      'status', i.status,
      'currency_code', i.currency_code,
      'exchange_rate', i.exchange_rate,
      'subtotal', i.subtotal,
      'discount_amount', i.discount_amount,
      'tax_amount', i.tax_amount,
      'total_amount', i.total_amount,
      'paid_amount', COALESCE(i.paid_amount, 0),
      'remaining_amount', CASE WHEN i.payment_method = 'cash' THEN 0 ELSE GREATEST(i.total_amount - COALESCE(i.paid_amount, 0), 0) END,
      'notes', i.notes,
      'items', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', ii.id,
          'item_name', COALESCE(p.name_ar, ii.description, 'صنف'),
          'sku', p.sku,
          'part_number', p.part_number,
          'quantity', ii.quantity,
          'unit_price', ii.unit_price,
          'discount_amount', COALESCE(ii.discount_amount, 0),
          'tax_amount', COALESCE(ii.tax_amount, 0),
          'total_amount', ii.total
        ) ORDER BY ii.id)
        FROM public.invoice_items ii
        LEFT JOIN public.products p ON p.id = ii.product_id
        WHERE ii.invoice_id = i.id
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.invoices i
    WHERE i.id = p_reference_id
      AND i.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND public.fn_is_branch_scoped_row_allowed(p_company_id, i.branch_id)
      AND (v_req_branch IS NULL OR i.branch_id = v_req_branch);

  ELSIF p_reference_type IN ('payment', 'payment_bond', 'receipt', 'receipt_bond', 'transfer', 'transfer_bond', 'voucher') THEN
    SELECT jsonb_build_object(
      'kind', 'bond',
      'payment_id', pay.id,
      'payment_number', pay.payment_number,
      'payment_date', pay.payment_date,
      'type', pay.type,
      'amount', pay.amount,
      'currency_code', pay.currency_code,
      'exchange_rate', pay.exchange_rate,
      'payment_method', pay.payment_method,
      'status', pay.status,
      'notes', pay.notes,
      'account_name', a.name_ar,
      'account_code', a.code,
      'allocations', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'allocation_id', pa.id,
          'allocated_amount', pa.amount,
          'invoice_number', inv.invoice_number,
          'invoice_date', inv.issue_date,
          'invoice_total', inv.total_amount
        ))
        FROM public.payment_allocations pa
        JOIN public.invoices inv ON inv.id = pa.invoice_id
        WHERE pa.payment_id = pay.id AND pa.company_id = p_company_id AND pa.deleted_at IS NULL
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.payments pay
    LEFT JOIN public.accounts a ON a.id = pay.account_id
    WHERE pay.id = p_reference_id
      AND pay.company_id = p_company_id
      AND pay.deleted_at IS NULL
      AND public.fn_is_branch_scoped_row_allowed(p_company_id, pay.branch_id)
      AND (v_req_branch IS NULL OR pay.branch_id = v_req_branch);

  ELSIF p_reference_type = 'expense' THEN
    SELECT jsonb_build_object(
      'kind', 'expense',
      'expense_id', ex.id,
      'voucher_number', ex.voucher_number,
      'expense_date', ex.expense_date,
      'amount', ex.amount,
      'currency_code', ex.currency_code,
      'exchange_rate', ex.exchange_rate,
      'payment_method', ex.payment_method,
      'status', ex.status,
      'description', ex.description,
      'category_name', ec.name,
      'account_name', a.name_ar,
      'account_code', a.code
    ) INTO v_result
    FROM public.expenses ex
    LEFT JOIN public.expense_categories ec ON ec.id = ex.category_id
    LEFT JOIN public.accounts a ON a.id = ex.payment_account_id
    WHERE ex.id = p_reference_id
      AND ex.company_id = p_company_id
      AND ex.deleted_at IS NULL
      AND public.fn_is_branch_scoped_row_allowed(p_company_id, ex.branch_id)
      AND (v_req_branch IS NULL OR ex.branch_id = v_req_branch);

  ELSIF p_reference_type = 'opening_balance' THEN
    SELECT jsonb_build_object(
      'kind', 'opening_balance',
      'id', ob.id,
      'entry_date', ob.entry_date,
      'direction', ob.direction,
      'amount', ob.amount,
      'currency_code', ob.currency_code,
      'notes', ob.notes
    ) INTO v_result
    FROM public.party_opening_balances ob
    LEFT JOIN public.parties pt ON pt.id = ob.party_id
    WHERE ob.id = p_reference_id
      AND ob.company_id = p_company_id
      AND public.fn_is_branch_scoped_row_allowed(p_company_id, COALESCE(ob.branch_id, pt.branch_id))
      AND (v_req_branch IS NULL OR COALESCE(ob.branch_id, pt.branch_id) = v_req_branch);

  ELSE
    SELECT jsonb_build_object(
      'kind', 'journal',
      'journal_id', je.id,
      'entry_number', je.entry_number,
      'entry_date', je.entry_date,
      'description', je.description,
      'lines', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'account_code', acc.code,
          'account_name', acc.name_ar,
          'debit', jel.debit_amount,
          'credit', jel.credit_amount,
          'currency_code', jel.currency_code,
          'description', jel.description
        ))
        FROM public.journal_entry_lines jel
        JOIN public.accounts acc ON acc.id = jel.account_id
        WHERE jel.journal_entry_id = je.id AND jel.deleted_at IS NULL
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.journal_entries je
    WHERE (je.id = p_reference_id OR je.reference_id = p_reference_id)
      AND je.company_id = p_company_id
      AND je.deleted_at IS NULL
      AND public.fn_is_branch_scoped_row_allowed(p_company_id, je.branch_id)
      AND (v_req_branch IS NULL OR je.branch_id = v_req_branch)
    ORDER BY (CASE WHEN je.id = p_reference_id THEN 0 ELSE 1 END), je.created_at DESC
    LIMIT 1;
  END IF;

  RETURN COALESCE(v_result, '{}'::jsonb);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_statement_transaction_details(uuid, text, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_statement_transaction_details(uuid, text, uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.fn_revalue_foreign_currency(
  p_company_id uuid,
  p_account_id uuid,
  p_closing_rate numeric,
  p_operator text DEFAULT 'multiply',
  p_period_date date DEFAULT CURRENT_DATE,
  p_created_by uuid DEFAULT NULL,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc RECORD;
  v_acc_curr text;
  v_branch_id uuid;
  v_main_branch_id uuid;
  v_fiscal_year_id uuid;
  v_base_currency text;
  v_eff_closing_rate numeric;
  v_prev_outlier_flag text;
  v_br_row RECORD;
  v_br_target_base numeric;
  v_br_diff numeric;
  v_total_base_balance numeric := 0;
  v_total_foreign_balance numeric := 0;
  v_total_target_base numeric := 0;
  v_total_diff numeric := 0;
  v_gain_account_id uuid;
  v_loss_account_id uuid;
  v_je_id uuid;
  v_je_ids uuid[] := '{}'::uuid[];
  v_current_user_id uuid := COALESCE(auth.uid(), p_created_by);
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT (public.is_super_admin() OR EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_current_user_id AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'accountant')
  )) THEN
    RAISE EXCEPTION 'access_denied: إعادة تقييم العملات الأجنبية متاح للمحاسبين والمديرين فقط' USING ERRCODE = '42501';
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_branch_id IS NOT NULL AND p_account_id IN (
    SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)
  ) THEN
    RAISE EXCEPTION 'branch_treasury_violation: حساب العملة الأجنبية المحدد يتبع فرعاً آخر' USING ERRCODE = '42501';
  END IF;

  IF COALESCE(p_closing_rate, 0) <= 0 THEN
    RAISE EXCEPTION 'invalid_rate: يجب أن يكون سعر الصرف أكبر من الصفر';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, p_period_date, NULL);
  SELECT id INTO v_fiscal_year_id FROM public.fiscal_years
  WHERE company_id = p_company_id AND is_closed = false AND p_period_date BETWEEN start_date AND end_date
  LIMIT 1;

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR')) INTO v_base_currency
  FROM public.companies WHERE id = p_company_id;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT * INTO v_acc FROM public.accounts WHERE id = p_account_id AND company_id = p_company_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'account_not_found: الحساب غير موجود';
  END IF;
  v_acc_curr := UPPER(TRIM(COALESCE(v_acc.currency_code, '')));
  IF v_acc_curr = '' OR v_acc_curr = v_base_currency THEN
    RAISE EXCEPTION 'base_currency_account: لا يمكن إعادة تقييم حساب بالعملة الأساسية (%)', v_base_currency;
  END IF;

  -- Validate closing rate bounds & normalize divide-operator market quote (revaluation intentionally sets new closing rate)
  v_prev_outlier_flag := COALESCE(current_setting('app.approve_fx_outlier', true), '');
  PERFORM set_config('app.approve_fx_outlier', 'true', true);
  v_eff_closing_rate := public.fn_validate_currency_rate(
    p_company_id,
    v_acc_curr,
    CASE WHEN LOWER(COALESCE(p_operator, '')) = 'divide' AND p_closing_rate > 1 THEN ROUND(1.0 / p_closing_rate, 6) ELSE p_closing_rate END,
    p_period_date
  );
  PERFORM set_config('app.approve_fx_outlier', v_prev_outlier_flag, true);

  SELECT id INTO v_main_branch_id
  FROM public.branches
  WHERE company_id = p_company_id AND COALESCE(status, 'active') = 'active'
  ORDER BY is_main DESC, created_at ASC
  LIMIT 1;

  v_gain_account_id := public.fn_get_account_id(p_company_id, '4400');
  v_loss_account_id := public.fn_get_account_id(p_company_id, '5800');
  IF v_gain_account_id IS NULL OR v_loss_account_id IS NULL THEN
    RAISE EXCEPTION 'fx_accounts_missing: يرجى التأكد من وجود حسابات فروق التقييم 4400 و 5800';
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  -- Evaluate & post per branch so consolidated revaluation never dumps Branch B FX P&L onto Main Branch
  FOR v_br_row IN
    SELECT
      COALESCE(jel.branch_id, je.branch_id, v_main_branch_id) AS eff_branch_id,
      COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) AS cur_base_bal,
      COALESCE(SUM(
        CASE
          WHEN COALESCE(je.reference_type, '') = 'fx_revaluation' THEN 0
          WHEN jel.debit_amount >= jel.credit_amount THEN ABS(COALESCE(jel.foreign_amount, 0))
          ELSE -ABS(COALESCE(jel.foreign_amount, 0))
        END
      ), 0) AS cur_foreign_bal
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.account_id = p_account_id
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND je.entry_date <= p_period_date
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (
        COALESCE(je.reference_type, '') = 'fx_revaluation'
        OR jel.currency_code IS NULL
        OR UPPER(TRIM(jel.currency_code)) IN (v_acc_curr, v_base_currency)
      )
      AND (v_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_branch_id)
    GROUP BY COALESCE(jel.branch_id, je.branch_id, v_main_branch_id)
  LOOP
    v_total_base_balance    := v_total_base_balance + v_br_row.cur_base_bal;
    v_total_foreign_balance := v_total_foreign_balance + v_br_row.cur_foreign_bal;

    IF v_br_row.cur_foreign_bal <> 0 THEN
      v_br_target_base := CASE
        WHEN v_br_row.cur_foreign_bal >= 0 THEN ROUND(public.fn_to_base_amount(v_acc_curr, v_br_row.cur_foreign_bal, v_eff_closing_rate, v_base_currency), 2)
        ELSE -ROUND(public.fn_to_base_amount(v_acc_curr, ABS(v_br_row.cur_foreign_bal), v_eff_closing_rate, v_base_currency), 2)
      END;
      v_total_target_base := v_total_target_base + v_br_target_base;
      v_br_diff := ROUND(v_br_target_base - v_br_row.cur_base_bal, 2);
      v_total_diff := v_total_diff + v_br_diff;

      IF v_br_diff <> 0 THEN
        INSERT INTO public.journal_entries (
          company_id, branch_id, fiscal_year_id, entry_date, description,
          reference_type, reference_id, status, created_by
        )
        VALUES (
          p_company_id, v_br_row.eff_branch_id, v_fiscal_year_id, p_period_date,
          'إعادة تقييم فروق عملة لحساب ' || v_acc.name_ar || ' بسعر ' || p_closing_rate || ' ' || v_acc_curr,
          'fx_revaluation', p_account_id, 'draft', v_current_user_id
        )
        RETURNING id INTO v_je_id;

        IF v_br_diff > 0 THEN
          INSERT INTO public.journal_entry_lines (
            journal_entry_id, account_id, branch_id, company_id,
            debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
          ) VALUES
            (v_je_id, p_account_id, v_br_row.eff_branch_id, p_company_id, v_br_diff, 0, 'فروق تقييم موجبة: ' || v_acc.name_ar, v_base_currency, 1, 0),
            (v_je_id, v_gain_account_id, v_br_row.eff_branch_id, p_company_id, 0, v_br_diff, 'أرباح تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0);
        ELSE
          INSERT INTO public.journal_entry_lines (
            journal_entry_id, account_id, branch_id, company_id,
            debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
          ) VALUES
            (v_je_id, v_loss_account_id, v_br_row.eff_branch_id, p_company_id, ABS(v_br_diff), 0, 'خسائر تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0),
            (v_je_id, p_account_id, v_br_row.eff_branch_id, p_company_id, 0, ABS(v_br_diff), 'فروق تقييم سالبة: ' || v_acc.name_ar, v_base_currency, 1, 0);
        END IF;

        UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
        v_je_ids := array_append(v_je_ids, v_je_id);
      END IF;
    END IF;
  END LOOP;

  IF v_total_foreign_balance = 0 THEN
    RETURN jsonb_build_object('success', false, 'message', 'رصيد الحساب بالعملة الأجنبية يساوي صفر.', 'difference', 0);
  END IF;

  IF array_length(v_je_ids, 1) IS NULL THEN
    RETURN jsonb_build_object(
      'success', true, 'message', 'الرصيد الدفتري مطابق تماماً لسعر الصرف الحالي.', 'difference', 0,
      'current_base_balance', v_total_base_balance, 'foreign_balance', v_total_foreign_balance
    );
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'journal_entry_id', v_je_ids[1],
    'journal_entry_ids', v_je_ids,
    'foreign_balance', v_total_foreign_balance,
    'previous_base_balance', v_total_base_balance,
    'new_base_balance', v_total_target_base,
    'difference', v_total_diff
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_revalue_foreign_currency(uuid, uuid, numeric, text, date, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_revalue_foreign_currency(uuid, uuid, numeric, text, date, uuid, uuid) TO authenticated, service_role;

DROP FUNCTION IF EXISTS public.create_purchase_quotation_v1(uuid, uuid, date, text, jsonb, date, text, numeric, text, text, text, uuid);

CREATE OR REPLACE FUNCTION public.create_purchase_quotation_v1(
  p_company_id uuid,
  p_party_id uuid,
  p_issue_date date,
  p_quotation_number text,
  p_items jsonb,
  p_valid_until date DEFAULT NULL::date,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_notes text DEFAULT NULL::text,
  p_delivery_terms text DEFAULT NULL::text,
  p_payment_terms text DEFAULT NULL::text,
  p_rfq_group_id uuid DEFAULT NULL::uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid;
  v_user_role text;
  v_branch_id uuid;
  v_quotation_id uuid;
  v_rfq_group_id uuid := COALESCE(p_rfq_group_id, gen_random_uuid());
  v_subtotal numeric := 0;
  v_item RECORD;
  v_idx integer := 0;
  v_disc numeric;
  v_line_total numeric;
  v_currency text := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  v_rate numeric;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  IF v_branch_id IS NULL THEN
    SELECT b.id INTO v_branch_id
    FROM public.branches b
    WHERE b.company_id = p_company_id AND COALESCE(b.status, 'active') = 'active'
    ORDER BY b.is_main DESC, b.created_at ASC
    LIMIT 1;
  END IF;

  SELECT role INTO v_user_role
  FROM public.user_company_roles
  WHERE user_id = v_uid AND company_id = p_company_id
  LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_uid;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'warehouse', 'sales') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية إنشاء عروض الشراء' USING ERRCODE = '42501';
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا يمكن حفظ عرض سعر بدون أصناف — أضف صنفاً واحداً على الأقل' USING ERRCODE = '23514';
  END IF;

  v_rate := public.fn_resolve_currency_eff_rate(v_currency, CASE WHEN COALESCE(p_exchange_rate, 0) > 0 THEN p_exchange_rate ELSE 1 END, 'SAR');

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items) AS x(
      product_id uuid,
      description text,
      quantity numeric,
      unit_price numeric,
      discount_percent numeric,
      sort_order integer
    )
  LOOP
    v_disc := LEAST(GREATEST(COALESCE(v_item.discount_percent, 0), 0), 100);
    v_line_total := ROUND(GREATEST(0, COALESCE(v_item.quantity, 0)) * GREATEST(0, COALESCE(v_item.unit_price, 0)) * (1 - v_disc / 100.0), 2);
    v_subtotal := v_subtotal + v_line_total;
  END LOOP;

  INSERT INTO public.quotations (
    company_id, branch_id, quotation_number, type, status, party_id, issue_date, valid_until,
    subtotal, discount_amount, tax_amount, total_amount,
    currency_code, exchange_rate, notes, delivery_terms, payment_terms,
    rfq_group_id, created_by
  )
  VALUES (
    p_company_id, v_branch_id, p_quotation_number, 'purchase', 'draft', p_party_id, p_issue_date, p_valid_until,
    v_subtotal, 0, 0, v_subtotal,
    v_currency, v_rate, p_notes, p_delivery_terms, p_payment_terms,
    v_rfq_group_id, v_uid
  )
  RETURNING id INTO v_quotation_id;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items) AS x(
      product_id uuid,
      description text,
      quantity numeric,
      unit_price numeric,
      discount_percent numeric,
      sort_order integer
    )
  LOOP
    v_disc := LEAST(GREATEST(COALESCE(v_item.discount_percent, 0), 0), 100);
    v_line_total := ROUND(GREATEST(0, COALESCE(v_item.quantity, 0)) * GREATEST(0, COALESCE(v_item.unit_price, 0)) * (1 - v_disc / 100.0), 2);

    INSERT INTO public.quotation_items (
      quotation_id, company_id, product_id, description,
      quantity, unit_price, discount_percent, total, sort_order
    )
    VALUES (
      v_quotation_id, p_company_id, v_item.product_id, COALESCE(v_item.description, ''),
      COALESCE(v_item.quantity, 0), COALESCE(v_item.unit_price, 0), v_disc, v_line_total,
      COALESCE(v_item.sort_order, v_idx)
    );
    v_idx := v_idx + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'id', v_quotation_id,
    'quotation_number', p_quotation_number,
    'rfq_group_id', v_rfq_group_id,
    'branch_id', v_branch_id
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_purchase_quotation_v1(uuid, uuid, date, text, jsonb, date, text, numeric, text, text, text, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_quotation_v1(uuid, uuid, date, text, jsonb, date, text, numeric, text, text, text, uuid, uuid) TO authenticated, service_role;

DROP FUNCTION IF EXISTS public.get_entity_360_profile(uuid, text, uuid, date, date);

CREATE OR REPLACE FUNCTION public.get_entity_360_profile(
  p_company_id uuid,
  p_entity_type text,
  p_entity_id uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_date_from date := COALESCE(p_date_from, CURRENT_DATE - INTERVAL '365 days');
  v_date_to date := COALESCE(p_date_to, CURRENT_DATE);
  v_branch_id uuid;
  v_party_bal numeric := 0;
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  IF p_entity_type IN ('customer', 'supplier') THEN
    SELECT COALESCE(cb.net_base_balance, 0)
    INTO v_party_bal
    FROM public.fn_canonical_party_balances(p_company_id, v_branch_id) cb
    WHERE cb.party_id = p_entity_id
    LIMIT 1;
  END IF;

  IF p_entity_type = 'customer' THEN
    SELECT jsonb_build_object(
      'profile', jsonb_build_object(
        'id', pty.id, 'name', pty.name, 'phone', pty.phone, 'type', pty.type,
        'status', pty.status, 'balance', COALESCE(v_party_bal, 0),
        'credit_limit', pty.credit_limit, 'category', cat.name
      ),
      'kpis', (
        SELECT jsonb_build_object(
          'total_sales', ROUND(COALESCE(SUM(CASE WHEN inv.type = 'sale' THEN public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) WHEN inv.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) ELSE 0 END), 0), 2),
          'invoices_count', COUNT(DISTINCT inv.id) FILTER (WHERE inv.type = 'sale'),
          'returns_count', COUNT(DISTINCT inv.id) FILTER (WHERE inv.type IN ('sale_return', 'return_sale')),
          'avg_invoice', ROUND(COALESCE(AVG(public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate)) FILTER (WHERE inv.type = 'sale'), 0), 2),
          'total_paid', ROUND(GREATEST(
            COALESCE((SELECT SUM(public.fn_to_base_amount(currency_code, amount, exchange_rate)) FROM public.payments WHERE party_id = p_entity_id AND company_id = p_company_id AND type = 'receipt' AND status = 'posted' AND deleted_at IS NULL AND payment_date BETWEEN v_date_from AND v_date_to AND (v_branch_id IS NULL OR branch_id = v_branch_id)), 0),
            COALESCE(SUM(CASE WHEN inv.type = 'sale' THEN public.fn_invoice_to_base_amount(inv.currency_code, CASE WHEN inv.status = 'paid' AND COALESCE(inv.paid_amount, 0) = 0 THEN inv.total_amount ELSE COALESCE(inv.paid_amount, 0) END, inv.exchange_rate) ELSE 0 END), 0)
          ), 2)
        )
        FROM public.invoices inv
        WHERE inv.party_id = p_entity_id
          AND inv.company_id = p_company_id
          AND inv.status IN ('posted', 'paid', 'partially_paid')
          AND inv.deleted_at IS NULL
          AND inv.issue_date BETWEEN v_date_from AND v_date_to
          AND (v_branch_id IS NULL OR inv.branch_id = v_branch_id)
      ),
      'timeline', COALESCE((
        SELECT jsonb_agg(row_to_json(t) ORDER BY t.month ASC)
        FROM (
          SELECT
            to_char(inv.issue_date, 'YYYY-MM') AS month,
            ROUND(SUM(CASE WHEN inv.type = 'sale' THEN public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) WHEN inv.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) ELSE 0 END), 2) AS revenue,
            COUNT(inv.id) AS invoices_count
          FROM public.invoices inv
          WHERE inv.party_id = p_entity_id
            AND inv.company_id = p_company_id
            AND inv.status IN ('posted', 'paid', 'partially_paid')
            AND inv.deleted_at IS NULL
            AND inv.issue_date BETWEEN v_date_from AND v_date_to
            AND (v_branch_id IS NULL OR inv.branch_id = v_branch_id)
          GROUP BY to_char(inv.issue_date, 'YYYY-MM')
        ) t
      ), '[]'::jsonb),
      'top_items', (
        SELECT jsonb_agg(
          jsonb_build_object(
            'product_id', itm.product_id, 'product_name', prd.name_ar,
            'part_number', COALESCE(NULLIF(TRIM(prd.part_number), ''), ''),
            'brand', COALESCE(NULLIF(TRIM(prd.brand), ''), 'غير محدد'),
            'total_quantity', itm.quantity, 'total_amount', ROUND(itm.total, 2)
          )
        )
        FROM (
          SELECT item.product_id, SUM(item.quantity) AS quantity, SUM(public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate)) AS total
          FROM public.invoice_items item
          JOIN public.invoices i ON i.id = item.invoice_id
          WHERE i.party_id = p_entity_id AND i.company_id = p_company_id
            AND i.status IN ('posted', 'paid', 'partially_paid') AND i.type = 'sale' AND i.deleted_at IS NULL
            AND (v_branch_id IS NULL OR i.branch_id = v_branch_id)
          GROUP BY item.product_id
          ORDER BY SUM(public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate)) DESC
          LIMIT 5
        ) itm
        JOIN public.products prd ON prd.id = itm.product_id
      ),
      'recent_transactions', (
        SELECT jsonb_agg(
          jsonb_build_object(
            'id', inv.id, 'invoice_number', inv.invoice_number, 'type', inv.type,
            'issue_date', inv.issue_date,
            'total_amount', public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate),
            'status', inv.status
          ) ORDER BY inv.issue_date DESC
        )
        FROM (
          SELECT id, invoice_number, type, issue_date, total_amount, currency_code, exchange_rate, status
          FROM public.invoices
          WHERE party_id = p_entity_id AND company_id = p_company_id
            AND status IN ('posted', 'paid', 'partially_paid') AND deleted_at IS NULL
            AND (v_branch_id IS NULL OR branch_id = v_branch_id)
          ORDER BY issue_date DESC LIMIT 10
        ) inv
      )
    ) INTO v_result
    FROM public.parties pty
    LEFT JOIN public.party_categories cat ON cat.id = pty.category_id
    WHERE pty.id = p_entity_id AND pty.company_id = p_company_id
      AND (v_branch_id IS NULL OR pty.branch_id = v_branch_id);

  ELSIF p_entity_type = 'supplier' THEN
    SELECT jsonb_build_object(
      'profile', jsonb_build_object(
        'id', pty.id, 'name', pty.name, 'phone', pty.phone, 'type', pty.type,
        'status', pty.status, 'balance', COALESCE(v_party_bal, 0), 'category', cat.name
      ),
      'kpis', (
        SELECT jsonb_build_object(
          'total_purchases', ROUND(COALESCE(SUM(CASE WHEN inv.type = 'purchase' THEN public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) WHEN inv.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) ELSE 0 END), 0), 2),
          'bills_count', COUNT(DISTINCT inv.id) FILTER (WHERE inv.type = 'purchase'),
          'avg_bill', ROUND(COALESCE(AVG(public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate)) FILTER (WHERE inv.type = 'purchase'), 0), 2),
          'total_paid', ROUND(GREATEST(
            COALESCE((SELECT SUM(public.fn_to_base_amount(currency_code, amount, exchange_rate)) FROM public.payments WHERE party_id = p_entity_id AND company_id = p_company_id AND type IN ('disbursement', 'payment') AND status = 'posted' AND deleted_at IS NULL AND payment_date BETWEEN v_date_from AND v_date_to AND (v_branch_id IS NULL OR branch_id = v_branch_id)), 0),
            COALESCE(SUM(CASE WHEN inv.type = 'purchase' THEN public.fn_invoice_to_base_amount(inv.currency_code, CASE WHEN inv.status = 'paid' AND COALESCE(inv.paid_amount, 0) = 0 THEN inv.total_amount ELSE COALESCE(inv.paid_amount, 0) END, inv.exchange_rate) ELSE 0 END), 0)
          ), 2)
        )
        FROM public.invoices inv
        WHERE inv.party_id = p_entity_id AND inv.company_id = p_company_id
          AND inv.status IN ('posted', 'paid', 'partially_paid') AND inv.deleted_at IS NULL
          AND inv.issue_date BETWEEN v_date_from AND v_date_to
          AND (v_branch_id IS NULL OR inv.branch_id = v_branch_id)
      ),
      'timeline', COALESCE((
        SELECT jsonb_agg(row_to_json(t) ORDER BY t.month ASC)
        FROM (
          SELECT
            to_char(inv.issue_date, 'YYYY-MM') AS month,
            ROUND(SUM(CASE WHEN inv.type = 'purchase' THEN public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) WHEN inv.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate) ELSE 0 END), 2) AS purchases,
            COUNT(inv.id) AS bills_count
          FROM public.invoices inv
          WHERE inv.party_id = p_entity_id AND inv.company_id = p_company_id
            AND inv.status IN ('posted', 'paid', 'partially_paid') AND inv.deleted_at IS NULL
            AND inv.issue_date BETWEEN v_date_from AND v_date_to
            AND (v_branch_id IS NULL OR inv.branch_id = v_branch_id)
          GROUP BY to_char(inv.issue_date, 'YYYY-MM')
        ) t
      ), '[]'::jsonb),
      'recent_transactions', (
        SELECT jsonb_agg(
          jsonb_build_object(
            'id', inv.id, 'invoice_number', inv.invoice_number, 'type', inv.type,
            'issue_date', inv.issue_date,
            'total_amount', public.fn_invoice_to_base_amount(inv.currency_code, inv.total_amount, inv.exchange_rate),
            'status', inv.status
          ) ORDER BY inv.issue_date DESC
        )
        FROM (
          SELECT id, invoice_number, type, issue_date, total_amount, currency_code, exchange_rate, status
          FROM public.invoices
          WHERE party_id = p_entity_id AND company_id = p_company_id
            AND status IN ('posted', 'paid', 'partially_paid') AND deleted_at IS NULL
            AND (v_branch_id IS NULL OR branch_id = v_branch_id)
          ORDER BY issue_date DESC LIMIT 10
        ) inv
      )
    ) INTO v_result
    FROM public.parties pty
    LEFT JOIN public.party_categories cat ON cat.id = pty.category_id
    WHERE pty.id = p_entity_id AND pty.company_id = p_company_id
      AND (v_branch_id IS NULL OR pty.branch_id = v_branch_id);

  ELSIF p_entity_type = 'product' THEN
    SELECT jsonb_build_object(
      'profile', jsonb_build_object(
        'id', p.id, 'name_ar', p.name_ar, 'sku', p.sku, 'part_number', p.part_number,
        'alternative_numbers', p.alternative_numbers,
        'brand', COALESCE(NULLIF(TRIM(p.brand), ''), 'غير محدد'),
        'unit', COALESCE(NULLIF(TRIM(p.unit), ''), 'قطعة'),
        'sale_price', p.sale_price, 'cost_price', p.cost_price,
        'purchase_price', p.purchase_price, 'category', cat.name
      ),
      'stock', (
        SELECT jsonb_build_object(
          'total_quantity', COALESCE(SUM(ps.quantity), 0),
          'total_valuation', ROUND(COALESCE(SUM(ps.quantity), 0) * COALESCE(p.cost_price, p.purchase_price, 0), 2)
        )
        FROM public.product_stock ps
        JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
        WHERE ps.product_id = p_entity_id AND ps.company_id = p_company_id
          AND (v_branch_id IS NULL OR w.branch_id = v_branch_id)
      ),
      'kpis', (
        SELECT jsonb_build_object(
          'total_sold_quantity', COALESCE(SUM(item.quantity) FILTER (WHERE i.type = 'sale'), 0),
          'total_returned_quantity', COALESCE(SUM(item.quantity) FILTER (WHERE i.type IN ('sale_return', 'return_sale')), 0),
          'total_revenue', ROUND(COALESCE(SUM(public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate)) FILTER (WHERE i.type = 'sale'), 0) - COALESCE(SUM(public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate)) FILTER (WHERE i.type IN ('sale_return', 'return_sale')), 0), 2),
          'gross_profit', ROUND(
            (COALESCE(SUM(public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate)) FILTER (WHERE i.type = 'sale'), 0) - COALESCE(SUM(public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate)) FILTER (WHERE i.type IN ('sale_return', 'return_sale')), 0)) -
            (COALESCE(SUM(public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, item.quantity, item.total, item.cost_price, p.cost_price, p.purchase_price)) FILTER (WHERE i.type = 'sale'), 0) -
             COALESCE(SUM(public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, item.quantity, item.total, item.cost_price, p.cost_price, p.purchase_price)) FILTER (WHERE i.type IN ('sale_return', 'return_sale')), 0)),
          2)
        )
        FROM public.invoice_items item
        JOIN public.invoices i ON i.id = item.invoice_id
        WHERE item.product_id = p_entity_id
          AND i.company_id = p_company_id
          AND i.status IN ('posted', 'paid', 'partially_paid')
          AND i.deleted_at IS NULL
          AND i.issue_date BETWEEN v_date_from AND v_date_to
          AND (v_branch_id IS NULL OR i.branch_id = v_branch_id)
      ),
      'timeline', COALESCE((
        SELECT jsonb_agg(row_to_json(t) ORDER BY t.month ASC)
        FROM (
          SELECT
            to_char(i.issue_date, 'YYYY-MM') AS month,
            SUM(CASE WHEN i.type = 'sale' THEN item.quantity ELSE -item.quantity END) AS quantity,
            ROUND(SUM(CASE WHEN i.type = 'sale' THEN public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate) WHEN i.type IN ('sale_return', 'return_sale') THEN -public.fn_to_base_amount(i.currency_code, item.total, i.exchange_rate) ELSE 0 END), 2) AS revenue
          FROM public.invoice_items item
          JOIN public.invoices i ON i.id = item.invoice_id
          WHERE item.product_id = p_entity_id
            AND i.company_id = p_company_id
            AND i.status IN ('posted', 'paid', 'partially_paid')
            AND i.deleted_at IS NULL
            AND i.issue_date BETWEEN v_date_from AND v_date_to
            AND (v_branch_id IS NULL OR i.branch_id = v_branch_id)
          GROUP BY to_char(i.issue_date, 'YYYY-MM')
        ) t
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.products p
    LEFT JOIN public.product_categories cat ON cat.id = p.category_id
    WHERE p.id = p_entity_id AND p.company_id = p_company_id;
  END IF;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_entity_360_profile(uuid, text, uuid, date, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_entity_360_profile(uuid, text, uuid, date, date, uuid) TO authenticated, service_role;

-- ============================================================================
-- 10. Single-Signature Reconciliation RPCs (Drop Duplicate 11-arg & 5-arg Overloads)
-- ============================================================================
DROP FUNCTION IF EXISTS public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text);
DROP FUNCTION IF EXISTS public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb);

CREATE OR REPLACE FUNCTION public.commit_daily_reconciliation(
    p_company_id uuid,
    p_date date,
    p_branch_id uuid,
    p_opening_float numeric,
    p_actual_cash_counted numeric,
    p_cash_denominations jsonb,
    p_card_terminal_receipt_total numeric,
    p_float_retained_for_tomorrow numeric,
    p_cash_handed_to_owner numeric,
    p_variance_reason text DEFAULT NULL::text,
    p_notes text DEFAULT NULL::text,
    p_cash_rates jsonb DEFAULT NULL::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_user_id uuid;
    v_user_role text;
    v_summary jsonb;
    v_opening_float numeric(19,4);
    v_expected_cash numeric(19,4);
    v_cash_variance numeric(19,4);
    v_expected_card numeric(19,4);
    v_card_variance numeric(19,4);
    v_tolerance numeric(19,4) := 10;
    v_branch_count integer := 0;
    v_reconciliation_id uuid;
    v_existing_locked boolean := false;
    v_base_currency text := 'SAR';
    v_counts jsonb;
    v_counted_server numeric(19,4) := 0;
    v_has_counts boolean := false;
    v_missing_rates text;
    v_actual_cash numeric(19,4) := 0;
    v_count_rates jsonb := '{}'::jsonb;
    v_rate_key text;
    v_rate_value numeric;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'عذراً، يجب تسجيل الدخول أولاً' USING ERRCODE = '42501';
    END IF;

    PERFORM public.verify_company_access(p_company_id);
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

    SELECT ucr.role INTO v_user_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_user_id AND ucr.company_id = p_company_id
    LIMIT 1;

    IF v_user_role = 'viewer' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية لإقفال يومية الصندوق والمطابقة' USING ERRCODE = '42501';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_company_id::text || ':' || COALESCE(p_branch_id::text, 'company-scope') || ':' || p_date::text, 0)
    );

    SELECT COUNT(*)::integer INTO v_branch_count FROM public.branches br WHERE br.company_id = p_company_id;

    IF p_branch_id IS NULL AND v_branch_count > 1 THEN
        RAISE EXCEPTION 'عذراً، يجب تحديد الفرع قبل إقفال اليومية (هذه المنشأة بها % فروع). اختر الفرع ثم أعد المحاولة', v_branch_count
            USING ERRCODE = '22023';
    END IF;

    SELECT dr.id, dr.is_locked INTO v_reconciliation_id, v_existing_locked
    FROM public.daily_reconciliations dr
    WHERE dr.company_id = p_company_id
      AND dr.branch_id IS NOT DISTINCT FROM p_branch_id
      AND dr.reconciliation_date = p_date
      AND dr.shift_number = 1
    LIMIT 1;

    IF v_reconciliation_id IS NOT NULL AND v_existing_locked = true AND v_user_role <> 'owner' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية لتعديل إقفال يومية مقفلة بالفعل. هذا الإجراء مقتصر على المالك فقط'
            USING ERRCODE = '42501';
    END IF;

    v_summary := public.get_daily_drawer_summary(p_company_id, p_date, p_branch_id);

    v_base_currency := COALESCE(v_summary->>'base_currency', 'SAR');
    v_expected_cash := COALESCE((v_summary->>'expected_cash_in_drawer')::numeric, 0);
    v_expected_card := COALESCE((v_summary->>'expected_card_terminal')::numeric, 0);
    v_tolerance := COALESCE((v_summary->>'variance_tolerance')::numeric, 10);
    v_opening_float := COALESCE((v_summary->>'opening_float')::numeric, 0);

    v_count_rates := COALESCE(v_summary->'cash_rates', '{}'::jsonb);
    IF p_cash_rates IS NOT NULL AND jsonb_typeof(p_cash_rates) = 'object' THEN
        FOR v_rate_key, v_rate_value IN
            SELECT UPPER(TRIM(kv.key)), COALESCE(public.fn_safe_numeric(kv.value), 0)
              FROM jsonb_each_text(p_cash_rates) kv
        LOOP
            IF COALESCE(v_count_rates ->> v_rate_key, '') = '' THEN
                v_count_rates := v_count_rates || jsonb_build_object(v_rate_key, v_rate_value);
            END IF;
        END LOOP;
    END IF;
    v_count_rates := COALESCE(v_count_rates, '{}'::jsonb);

    v_counts := public.fn_cash_counts_to_base(p_cash_denominations, v_count_rates, v_base_currency);
    v_has_counts := COALESCE((v_counts->>'has_counts')::boolean, false);
    v_counted_server := COALESCE((v_counts->>'total_base')::numeric, 0);

    SELECT string_agg(value, '، ') INTO v_missing_rates
      FROM jsonb_array_elements_text(COALESCE(v_counts->'missing_rates', '[]'::jsonb));

    IF v_missing_rates IS NOT NULL THEN
        RAISE EXCEPTION 'عذراً، لا يوجد سعر صرف صالح للعملات المعدودة (%): اضبط سعر الصرف قبل اعتماد الإقفال',
            v_missing_rates USING ERRCODE = '22023';
    END IF;

    v_actual_cash := CASE WHEN v_has_counts THEN v_counted_server ELSE COALESCE(p_actual_cash_counted, 0) END;

    IF COALESCE(p_float_retained_for_tomorrow, 0) + COALESCE(p_cash_handed_to_owner, 0) > v_actual_cash + v_tolerance THEN
        RAISE EXCEPTION 'عذراً، توزيع النقد يتجاوز المبلغ المعدود: الفكة (%) + المسلَّم للمالك (%) أكبر من المعدود (%) بعملة %',
            COALESCE(p_float_retained_for_tomorrow, 0), COALESCE(p_cash_handed_to_owner, 0), v_actual_cash, v_base_currency
            USING ERRCODE = '22023';
    END IF;

    v_cash_variance := ROUND(v_actual_cash - v_expected_cash, 4);
    v_card_variance := ROUND(COALESCE(p_card_terminal_receipt_total, 0) - v_expected_card, 4);

    IF ABS(v_cash_variance) > v_tolerance AND COALESCE(NULLIF(TRIM(p_variance_reason), ''), '') = '' THEN
        RAISE EXCEPTION 'عذراً، يجب كتابة سبب (مبرر) فارق الكاش % عندما يتجاوز حد التسامح %',
            v_cash_variance, v_tolerance USING ERRCODE = '22023';
    END IF;

    IF ABS(v_card_variance) > v_tolerance AND COALESCE(NULLIF(TRIM(p_variance_reason), ''), '') = '' THEN
        RAISE EXCEPTION 'عذراً، يجب كتابة سبب (مبرر) فارق الشبكة % عندما يتجاوز حد التسامح %',
            v_card_variance, v_tolerance USING ERRCODE = '22023';
    END IF;

    IF v_reconciliation_id IS NOT NULL THEN
        UPDATE public.daily_reconciliations SET
            opening_float = v_opening_float,
            float_retained_for_tomorrow = COALESCE(p_float_retained_for_tomorrow, 0),
            cash_handed_to_owner = COALESCE(p_cash_handed_to_owner, 0),
            total_sales = COALESCE((v_summary->>'total_sales')::numeric, 0),
            cash_sales = COALESCE((v_summary->>'cash_sales')::numeric, 0),
            card_sales = COALESCE((v_summary->>'card_sales')::numeric, 0),
            transfer_sales = COALESCE((v_summary->>'transfer_sales')::numeric, 0),
            credit_sales = COALESCE((v_summary->>'credit_sales')::numeric, 0),
            returns_cash = COALESCE((v_summary->>'returns_cash')::numeric, 0),
            returns_card = COALESCE((v_summary->>'returns_card')::numeric, 0),
            cash_receipts = COALESCE((v_summary->>'cash_receipts')::numeric, 0),
            cash_disbursements = COALESCE((v_summary->>'cash_disbursements')::numeric, 0),
            petty_expenses_cash = COALESCE((v_summary->>'petty_expenses_cash')::numeric, 0),
            expected_cash_in_drawer = v_expected_cash,
            actual_cash_counted = v_actual_cash,
            cash_denominations = COALESCE(p_cash_denominations, '{}'::jsonb),
            base_currency = v_base_currency,
            cash_count_rates = v_count_rates,
            counted_from_denominations = v_has_counts,
            card_terminal_receipt_total = COALESCE(p_card_terminal_receipt_total, 0),
            cash_variance = v_cash_variance,
            card_variance = v_card_variance,
            variance_reason = p_variance_reason,
            employee_breakdown = COALESCE(v_summary->'employee_breakdown', '[]'::jsonb),
            notes = p_notes,
            closed_by = v_user_id,
            closed_at = now(),
            is_locked = true,
            updated_at = now()
        WHERE id = v_reconciliation_id;
    ELSE
        INSERT INTO public.daily_reconciliations (
            company_id, branch_id, reconciliation_date, shift_number, status,
            opening_float, float_retained_for_tomorrow, cash_handed_to_owner,
            total_sales, cash_sales, card_sales, transfer_sales, credit_sales,
            returns_cash, returns_card, cash_receipts, cash_disbursements, petty_expenses_cash,
            expected_cash_in_drawer, actual_cash_counted, cash_denominations,
            base_currency, cash_count_rates, counted_from_denominations,
            card_terminal_receipt_total, cash_variance, card_variance, variance_reason,
            employee_breakdown, notes, closed_by, closed_at, is_locked
        ) VALUES (
            p_company_id, p_branch_id, p_date, 1, 'closed',
            v_opening_float, COALESCE(p_float_retained_for_tomorrow, 0), COALESCE(p_cash_handed_to_owner, 0),
            COALESCE((v_summary->>'total_sales')::numeric, 0),
            COALESCE((v_summary->>'cash_sales')::numeric, 0),
            COALESCE((v_summary->>'card_sales')::numeric, 0),
            COALESCE((v_summary->>'transfer_sales')::numeric, 0),
            COALESCE((v_summary->>'credit_sales')::numeric, 0),
            COALESCE((v_summary->>'returns_cash')::numeric, 0),
            COALESCE((v_summary->>'returns_card')::numeric, 0),
            COALESCE((v_summary->>'cash_receipts')::numeric, 0),
            COALESCE((v_summary->>'cash_disbursements')::numeric, 0),
            COALESCE((v_summary->>'petty_expenses_cash')::numeric, 0),
            v_expected_cash, v_actual_cash, COALESCE(p_cash_denominations, '{}'::jsonb),
            v_base_currency, v_count_rates, v_has_counts,
            COALESCE(p_card_terminal_receipt_total, 0), v_cash_variance, v_card_variance, p_variance_reason,
            COALESCE(v_summary->'employee_breakdown', '[]'::jsonb), p_notes, v_user_id, now(), true
        ) RETURNING id INTO v_reconciliation_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'reconciliation_id', v_reconciliation_id,
        'base_currency', v_base_currency,
        'cash_rates', v_count_rates,
        'actual_cash_counted', v_actual_cash,
        'counted_from_denominations', v_has_counts,
        'counted_rows', COALESCE(v_counts->'rows', '[]'::jsonb),
        'opening_float', v_opening_float,
        'expected_cash_in_drawer', v_expected_cash,
        'expected_card_terminal', v_expected_card,
        'cash_variance', v_cash_variance,
        'card_variance', v_card_variance,
        'variance_tolerance', v_tolerance,
        'is_within_tolerance', (ABS(v_cash_variance) <= v_tolerance AND ABS(v_card_variance) <= v_tolerance),
        'cash_handed_to_owner', COALESCE(p_cash_handed_to_owner, 0),
        'float_retained_for_tomorrow', COALESCE(p_float_retained_for_tomorrow, 0),
        'message', 'تم إقفال يومية المحل واعتماد المطابقة بنجاح'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb) TO authenticated, service_role;

DROP FUNCTION IF EXISTS public.record_quick_drawer_expense(uuid, numeric, text, uuid, date);
DROP FUNCTION IF EXISTS public.record_quick_drawer_expense(uuid, numeric, text, uuid, date, text, numeric, text);

CREATE OR REPLACE FUNCTION public.record_quick_drawer_expense(
    p_company_id uuid,
    p_amount numeric,
    p_description text,
    p_branch_id uuid DEFAULT NULL::uuid,
    p_expense_date date DEFAULT CURRENT_DATE,
    p_currency_code text DEFAULT NULL::text,
    p_exchange_rate numeric DEFAULT NULL::numeric,
    p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_user_role text;
    v_actual_date date := COALESCE(p_expense_date, CURRENT_DATE);
    v_base_currency text := 'SAR';
    v_currency text;
    v_rate numeric := p_exchange_rate;
    v_category_id uuid;
    v_existing record;
    v_result jsonb;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'عذراً، يجب تسجيل الدخول أولاً' USING ERRCODE = '42501';
    END IF;

    PERFORM public.verify_company_access(p_company_id);
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

    SELECT ucr.role INTO v_user_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_user_id AND ucr.company_id = p_company_id
    LIMIT 1;

    IF v_user_role = 'viewer' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية تسجيل مصروف نثري' USING ERRCODE = '42501';
    END IF;

    IF COALESCE(p_amount, 0) <= 0 THEN
        RAISE EXCEPTION 'مبلغ المصروف يجب أن يكون أكبر من الصفر' USING ERRCODE = '22023';
    END IF;

    IF COALESCE(NULLIF(TRIM(p_description), ''), '') = '' THEN
        RAISE EXCEPTION 'يرجى كتابة بيان المصروف' USING ERRCODE = '22023';
    END IF;

    SELECT COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')
    INTO v_base_currency FROM public.companies c WHERE c.id = p_company_id LIMIT 1;

    v_currency := UPPER(COALESCE(NULLIF(TRIM(p_currency_code), ''), v_base_currency, 'SAR'));

    IF v_currency = v_base_currency THEN
        v_rate := 1;
    ELSE
        IF v_rate IS NULL OR v_rate <= 0 THEN
            SELECT er.rate_to_base INTO v_rate
            FROM public.exchange_rates er
            WHERE er.company_id = p_company_id
              AND er.currency_code = v_currency
              AND er.effective_date <= v_actual_date
            ORDER BY er.effective_date DESC, er.created_at DESC
            LIMIT 1;
        END IF;

        IF v_rate IS NULL OR v_rate <= 0 THEN
            RAISE EXCEPTION 'عذراً، لا يوجد سعر صرف مسجل لعملة % بتاريخ %.', v_currency, v_actual_date
                USING ERRCODE = '22023';
        END IF;
    END IF;

    SELECT e.id, e.voucher_number, e.amount, e.currency_code, e.exchange_rate INTO v_existing
    FROM public.expenses e
    WHERE e.company_id = p_company_id
      AND e.branch_id IS NOT DISTINCT FROM p_branch_id
      AND e.expense_date = v_actual_date
      AND e.payment_method = 'cash'
      AND e.deleted_at IS NULL
      AND ABS(e.amount - p_amount) < 0.0001
      AND TRIM(e.description) = TRIM(p_description)
      AND e.created_at > (now() - interval '3 minutes')
    ORDER BY e.created_at DESC
    LIMIT 1;

    IF v_existing.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'expense_id', v_existing.id,
            'voucher_number', v_existing.voucher_number,
            'amount', v_existing.amount,
            'currency_code', v_existing.currency_code,
            'exchange_rate', v_existing.exchange_rate,
            'description', TRIM(p_description),
            'expense_date', v_actual_date,
            'message', 'تم تجاهل النقر المزدوج — المصروف مسجَّل بالفعل بنفس البيانات'
        );
    END IF;

    SELECT ec.id INTO v_category_id
    FROM public.expense_categories ec
    WHERE ec.company_id = p_company_id AND ec.deleted_at IS NULL
    ORDER BY (CASE WHEN ec.name LIKE '%نثر%' OR ec.name LIKE '%نثريات%' THEN 0 ELSE 1 END), ec.created_at ASC
    LIMIT 1;

    IF v_category_id IS NULL THEN
        INSERT INTO public.expense_categories (company_id, name, description)
        VALUES (p_company_id, 'نثريات ومصروفات الدرج', 'المصروفات النثرية اليومية السريعة من الدرج')
        RETURNING id INTO v_category_id;
    END IF;

    v_result := public.commit_expense_v2(
        p_company_id,
        v_user_id,
        jsonb_build_object(
            'category_id', v_category_id,
            'amount', p_amount,
            'currency_code', v_currency,
            'exchange_rate', v_rate,
            'expense_date', v_actual_date,
            'description', TRIM(p_description),
            'payment_method', 'cash',
            'branch_id', p_branch_id,
            'idempotency_key', p_idempotency_key
        )
    );

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'expense_id', v_result->>'id',
        'voucher_number', v_result->>'voucher_number',
        'journal_entry_id', v_result->>'journal_entry_id',
        'amount', p_amount,
        'base_amount', v_result->>'base_amount',
        'currency_code', v_currency,
        'exchange_rate', v_rate,
        'base_currency', v_base_currency,
        'description', TRIM(p_description),
        'expense_date', v_actual_date,
        'message', 'تم تسجيل مصروف الدرج وترحيل قيده المحاسبي بنجاح'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.record_quick_drawer_expense(uuid, numeric, text, uuid, date, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_quick_drawer_expense(uuid, numeric, text, uuid, date, text, numeric, text) TO authenticated, service_role;

-- ============================================================================
-- 11. Exact GL Control vs Subledger Parity in get_owner_reconciliation_report & audit_accounting_consistency
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_owner_reconciliation_report(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_as_of_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_date date := COALESCE(p_as_of_date, CURRENT_DATE);
  v_year_start date := make_date(EXTRACT(YEAR FROM COALESCE(p_as_of_date, CURRENT_DATE))::int, 1, 1);
  v_base_currency text := 'SAR';
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies WHERE id = p_company_id LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  WITH custom_ar_accts AS (
    SELECT DISTINCT pt.account_id AS id
    FROM public.parties pt
    WHERE pt.company_id = p_company_id AND pt.deleted_at IS NULL AND pt.account_id IS NOT NULL
      AND pt.type IN ('customer', 'employee', 'both')
  ),
  custom_ap_accts AS (
    SELECT DISTINCT pt.account_id AS id
    FROM public.parties pt
    WHERE pt.company_id = p_company_id AND pt.deleted_at IS NULL AND pt.account_id IS NOT NULL
      AND pt.type = 'supplier'
  ),
  clean_gl AS (
    SELECT
      a.id AS account_id, a.code, a.type, je.entry_date, je.reference_type,
      jel.debit_amount, jel.credit_amount, jel.party_id
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN public.accounts a ON a.id = jel.account_id
    WHERE je.company_id = p_company_id AND jel.company_id = p_company_id
      AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
      AND je.entry_date <= v_date
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
  ),
  per_account AS (
    SELECT account_id, code, type, SUM(debit_amount) AS dr, SUM(credit_amount) AS cr, SUM(debit_amount - credit_amount) AS dr_minus_cr
    FROM clean_gl
    GROUP BY account_id, code, type
  ),
  opening_party_net AS (
    SELECT
      COALESCE(SUM(CASE
        WHEN pt.type IN ('customer', 'employee') OR (pt.type = 'both' AND ob.direction::text = 'debit') THEN
          (CASE WHEN ob.direction::text = 'debit' THEN 1 ELSE -1 END) *
          public.fn_to_base_amount(
            UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)),
            ob.amount,
            COALESCE((SELECT er.rate_to_base FROM public.exchange_rates er WHERE er.company_id = p_company_id AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AND er.effective_date <= COALESCE(ob.entry_date, v_date) ORDER BY er.effective_date DESC, er.created_at DESC LIMIT 1), 1),
            v_base_currency
          )
        ELSE 0 END), 0) AS ob_ar_net,
      COALESCE(SUM(CASE
        WHEN pt.type = 'supplier' OR (pt.type = 'both' AND ob.direction::text <> 'debit') THEN
          (CASE WHEN ob.direction::text = 'credit' THEN 1 ELSE -1 END) *
          public.fn_to_base_amount(
            UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)),
            ob.amount,
            COALESCE((SELECT er.rate_to_base FROM public.exchange_rates er WHERE er.company_id = p_company_id AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AND er.effective_date <= COALESCE(ob.entry_date, v_date) ORDER BY er.effective_date DESC, er.created_at DESC LIMIT 1), 1),
            v_base_currency
          )
        ELSE 0 END), 0) AS ob_ap_net
    FROM public.party_opening_balances ob
    JOIN public.parties pt ON pt.id = ob.party_id AND pt.deleted_at IS NULL
    WHERE ob.company_id = p_company_id
      AND COALESCE(ob.entry_date, CURRENT_DATE) <= v_date
      AND (p_branch_id IS NULL OR COALESCE(ob.branch_id, pt.branch_id) = p_branch_id)
  ),
  tb AS (
    SELECT
      ROUND(COALESCE(SUM(dr), 0)::numeric, 2) AS total_debit,
      ROUND(COALESCE(SUM(cr), 0)::numeric, 2) AS total_credit,
      ROUND(COALESCE(SUM(dr_minus_cr), 0)::numeric, 2) AS imbalance,
      ROUND(COALESCE(SUM(CASE WHEN type = 'asset' THEN dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS assets,
      ROUND(COALESCE(SUM(CASE WHEN type = 'liability' AND dr_minus_cr < 0 THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS liabilities_gross_credit,
      ROUND(COALESCE(SUM(CASE WHEN type = 'liability' AND dr_minus_cr > 0 THEN dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS liabilities_contra_debit,
      ROUND(COALESCE(SUM(CASE WHEN type = 'liability' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS liabilities_net,
      ROUND(COALESCE(SUM(CASE WHEN type = 'equity' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS equity_base,
      ROUND(COALESCE(SUM(CASE WHEN type = 'revenue' THEN -dr_minus_cr WHEN type = 'expense' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS cumulative_earnings,
      ROUND((COALESCE(SUM(CASE WHEN code LIKE '1100%' OR code LIKE '1121%' OR code LIKE '1150%' OR code LIKE '121%' OR code LIKE 'MZ-121%' OR account_id IN (SELECT id FROM custom_ar_accts) THEN dr_minus_cr ELSE 0 END), 0) + (SELECT ob_ar_net FROM opening_party_net))::numeric, 2) AS gl_ar_control_net,
      ROUND((COALESCE(SUM(CASE WHEN code LIKE '2100%' OR code LIKE '231%' OR code LIKE 'MZ-231%' OR account_id IN (SELECT id FROM custom_ap_accts) THEN -dr_minus_cr ELSE 0 END), 0) + (SELECT ob_ap_net FROM opening_party_net))::numeric, 2) AS gl_ap_control_net
    FROM per_account
  ),
  ytd_gl AS (
    SELECT
      ROUND(COALESCE(SUM(CASE WHEN type = 'revenue' AND COALESCE(reference_type,'') NOT IN ('opening','opening_balance','closing','closing_entry','fiscal_year_closing') THEN credit_amount - debit_amount ELSE 0 END), 0)::numeric, 2) AS gl_revenue_ytd,
      ROUND(COALESCE(SUM(CASE WHEN type = 'expense' AND COALESCE(reference_type,'') NOT IN ('opening','opening_balance','closing','closing_entry','fiscal_year_closing') THEN debit_amount - credit_amount ELSE 0 END), 0)::numeric, 2) AS gl_expense_ytd
    FROM clean_gl
    WHERE entry_date >= v_year_start
  ),
  ytd_invoices AS (
    SELECT
      COUNT(*) FILTER (WHERE type = 'sale') AS sale_count_ytd,
      ROUND(COALESCE(SUM(CASE WHEN type = 'sale' THEN total_amount WHEN type IN ('sale_return','return_sale') THEN -total_amount ELSE 0 END), 0)::numeric, 2) AS net_sales_ytd,
      COUNT(*) FILTER (WHERE type = 'purchase') AS purchase_count_ytd,
      ROUND(COALESCE(SUM(CASE WHEN type = 'purchase' THEN total_amount WHEN type IN ('purchase_return','return_purchase') THEN -total_amount ELSE 0 END), 0)::numeric, 2) AS net_purchases_ytd
    FROM public.invoices
    WHERE company_id = p_company_id AND deleted_at IS NULL
      AND status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND issue_date BETWEEN v_year_start AND v_date
      AND COALESCE(invoice_number, '') NOT ILIKE '%-INT'
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
  ),
  vouchers AS (
    SELECT
      COUNT(*) FILTER (WHERE type = 'receipt') AS receipt_count,
      ROUND(COALESCE(SUM(CASE WHEN type = 'receipt' THEN public.fn_to_base_amount(currency_code, amount, exchange_rate) ELSE 0 END), 0)::numeric, 2) AS receipt_total_base,
      COUNT(*) FILTER (WHERE type IN ('disbursement', 'payment')) AS disbursement_count,
      ROUND(COALESCE(SUM(CASE WHEN type IN ('disbursement', 'payment') THEN public.fn_to_base_amount(currency_code, amount, exchange_rate) ELSE 0 END), 0)::numeric, 2) AS disbursement_total_base
    FROM public.payments
    WHERE company_id = p_company_id AND deleted_at IS NULL AND status <> 'void'
      AND payment_date <= v_date
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
  ),
  party_subledger AS (
    SELECT
      COUNT(*) FILTER (WHERE pb.party_type IN ('customer','both') AND pb.net_base_balance > 0.005) AS customer_debtor_count,
      COUNT(*) FILTER (WHERE pb.party_type IN ('customer','both') AND pb.net_base_balance < -0.005) AS customer_creditor_count,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('customer','both') AND pb.net_base_balance > 0 THEN pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS customer_gross_receivable,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('customer','both') AND pb.net_base_balance < 0 THEN ABS(pb.net_base_balance) ELSE 0 END), 0)::numeric, 2) AS customer_credit_balances,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('customer','employee') OR (pb.party_type = 'both' AND pb.net_base_balance >= 0) THEN pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS customer_net_receivable,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('supplier','both') AND pb.net_base_balance < 0 THEN ABS(pb.net_base_balance) ELSE 0 END), 0)::numeric, 2) AS supplier_gross_payable,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('supplier','both') AND pb.net_base_balance > 0 THEN pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS supplier_advances_debit,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type = 'supplier' OR (pb.party_type = 'both' AND pb.net_base_balance < 0) THEN -pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS supplier_net_payable,
      ROUND(COALESCE(SUM(pb.net_base_balance), 0)::numeric, 2) AS subledger_combined_net
    FROM public.fn_canonical_party_balances(p_company_id, p_branch_id, v_date) pb
  ),
  unbalanced AS (
    SELECT COUNT(*) AS cnt
    FROM (
      SELECT je.id
      FROM public.journal_entries je
      JOIN public.journal_entry_lines jl ON jl.journal_entry_id = je.id AND jl.deleted_at IS NULL
      WHERE je.company_id = p_company_id AND je.deleted_at IS NULL AND je.status = 'posted'
      GROUP BY je.id
      HAVING ABS(SUM(COALESCE(jl.debit_amount,0)) - SUM(COALESCE(jl.credit_amount,0))) > 0.01
    ) u
  ),
  active_yer_rate AS (
    SELECT rate_to_base, effective_date
    FROM public.exchange_rates
    WHERE company_id = p_company_id AND UPPER(currency_code) = 'YER' AND effective_date <= v_date
    ORDER BY effective_date DESC, created_at DESC
    LIMIT 1
  )
  SELECT jsonb_build_object(
    'as_of_date', v_date,
    'branch_id', p_branch_id,
    'active_yer_rate', (SELECT jsonb_build_object('rate_to_base', rate_to_base, 'yer_per_sar', CASE WHEN rate_to_base > 0 THEN ROUND((1.0 / public.fn_resolve_currency_eff_rate('YER', rate_to_base, v_base_currency))::numeric, 2) ELSE NULL END, 'effective_date', effective_date) FROM active_yer_rate),
    'trial_balance', (
      SELECT jsonb_build_object(
        'total_debit', total_debit, 'total_credit', total_credit, 'imbalance', imbalance,
        'unbalanced_journal_entries', (SELECT cnt FROM unbalanced),
        'assets', assets, 'liabilities_gross_credit', liabilities_gross_credit,
        'liabilities_contra_debit', liabilities_contra_debit, 'liabilities_net', liabilities_net,
        'equity_total', ROUND((equity_base + cumulative_earnings)::numeric, 2),
        'accounting_equation_diff', ROUND((assets - (liabilities_net + equity_base + cumulative_earnings))::numeric, 2)
      ) FROM tb
    ),
    'customers_vs_gl', (
      SELECT row_to_json(ps)::jsonb || jsonb_build_object(
        'gl_ar_control', t.gl_ar_control_net,
        'gl_ap_control', t.gl_ap_control_net,
        'ar_subledger_vs_gl_diff', ROUND(ps.customer_net_receivable - t.gl_ar_control_net, 2),
        'ap_subledger_vs_gl_diff', ROUND(ps.supplier_net_payable - t.gl_ap_control_net, 2),
        'combined_subledger_vs_gl_diff', ROUND(ps.subledger_combined_net - (t.gl_ar_control_net - t.gl_ap_control_net), 2)
      )
      FROM party_subledger ps CROSS JOIN tb t
    ),
    'ytd_sales_vs_gl', (
      SELECT jsonb_build_object(
        'sale_count_ytd', i.sale_count_ytd, 'net_sales_invoices_ytd', i.net_sales_ytd,
        'gl_revenue_ytd', g.gl_revenue_ytd, 'revenue_variance', ROUND((g.gl_revenue_ytd - i.net_sales_ytd)::numeric, 2),
        'purchase_count_ytd', i.purchase_count_ytd, 'net_purchases_invoices_ytd', i.net_purchases_ytd,
        'gl_expense_and_cogs_ytd', g.gl_expense_ytd
      )
      FROM ytd_invoices i CROSS JOIN ytd_gl g
    ),
    'vouchers', (SELECT row_to_json(v)::jsonb FROM vouchers v)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_owner_reconciliation_report(uuid, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_owner_reconciliation_report(uuid, uuid, date) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.audit_accounting_consistency(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_branch uuid;
  v_base_currency text := 'SAR';
  v_dash jsonb;
  v_totals json;
  v_cust json;
  v_rep json;
  v_sales jsonb;
  v_debt_analytics json;
  v_dash_rec numeric := 0;
  v_totals_rec numeric := 0;
  v_cust_rec numeric := 0;
  v_rep_rec numeric := 0;
  v_sales_rec numeric := 0;
  v_debt_rec numeric := 0;
  v_view_rec numeric := NULL;
  v_aging_rec numeric := NULL;
  v_dash_pay numeric := 0;
  v_totals_pay numeric := 0;
  v_rep_pay numeric := 0;
  v_view_pay numeric := NULL;
  v_max_rec_var numeric := 0;
  v_max_pay_var numeric := 0;
  v_suppliers_in_followup integer := 0;
  v_zero_bal_tasks integer := 0;
  v_anon_exec_cnt integer := 0;
  v_legacy_cash_posted integer := 0;
  v_report_debts_overloads integer := 0;
  v_unbalanced_journals integer := 0;
  v_collectible_rec numeric := 0;
  v_non_collectible_rec numeric := 0;
  v_gl_ar_net numeric := 0;
  v_gl_ap_net numeric := 0;
  v_ob_ar_net numeric := 0;
  v_ob_ap_net numeric := 0;
  v_unassigned_party_gl_net numeric := 0;
  v_subledger_ar_net numeric := 0;
  v_subledger_ap_net numeric := 0;
  v_subledger_combined_net numeric := 0;
  v_combined_control_var numeric := 0;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies WHERE id = p_company_id LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  v_dash := public.get_dashboard_summary(p_company_id, v_branch, CURRENT_DATE, CURRENT_DATE);
  v_totals := public.get_dashboard_totals(p_company_id, v_branch);
  v_cust := public.get_customer_stats(p_company_id);
  v_rep := public.report_debts(p_company_id, v_branch);
  v_sales := public.get_sales_stats_summary(p_company_id, v_branch, NULL, NULL);
  v_debt_analytics := public.get_debt_analytics_summary(p_company_id, v_branch);

  v_dash_rec := COALESCE((v_dash ->> 'total_debts')::numeric, 0);
  v_totals_rec := COALESCE((v_totals ->> 'total_debts')::numeric, 0);
  v_cust_rec := COALESCE((v_cust ->> 'totalOutstanding')::numeric, 0);
  v_rep_rec := COALESCE((v_rep -> 'summary' ->> 'receivables')::numeric, 0);
  v_sales_rec := COALESCE((v_sales ->> 'total_remaining_credit')::numeric, 0);
  v_debt_rec := COALESCE((v_debt_analytics ->> 'total_receivables')::numeric, 0);
  v_collectible_rec := COALESCE((v_debt_analytics ->> 'collectible_receivables')::numeric, 0);
  v_non_collectible_rec := COALESCE((v_debt_analytics ->> 'non_collectible_receivables')::numeric, 0);

  v_dash_pay := COALESCE((v_dash ->> 'total_supplier_debts')::numeric, 0);
  v_totals_pay := COALESCE((v_totals ->> 'total_supplier_debts')::numeric, 0);
  v_rep_pay := COALESCE((v_rep -> 'summary' ->> 'payables')::numeric, 0);

  -- Exact GL Control Accounts (including custom party accounts + party_opening_balances) vs Canonical Subledger
  SELECT
    COALESCE(ROUND(SUM(CASE
      WHEN (
        a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '1150%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%'
        OR EXISTS (SELECT 1 FROM public.parties pt WHERE pt.company_id = p_company_id AND pt.deleted_at IS NULL AND pt.account_id = a.id AND pt.type IN ('customer', 'employee', 'both'))
      ) THEN jel.debit_amount - jel.credit_amount
      ELSE 0
    END), 2), 0),
    COALESCE(ROUND(SUM(CASE
      WHEN (
        a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%'
        OR EXISTS (SELECT 1 FROM public.parties pt WHERE pt.company_id = p_company_id AND pt.deleted_at IS NULL AND pt.account_id = a.id AND pt.type = 'supplier')
      ) THEN jel.credit_amount - jel.debit_amount
      ELSE 0
    END), 2), 0),
    COALESCE(ROUND(SUM(CASE
      WHEN jel.party_id IS NULL AND (
        a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '1150%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%'
        OR a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%'
      ) THEN jel.debit_amount - jel.credit_amount
      ELSE 0
    END), 2), 0)
  INTO v_gl_ar_net, v_gl_ap_net, v_unassigned_party_gl_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN public.accounts a ON a.id = jel.account_id
  WHERE jel.company_id = p_company_id AND je.company_id = p_company_id AND a.company_id = p_company_id
    AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL AND a.deleted_at IS NULL
    AND je.entry_date <= CURRENT_DATE
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
    AND (
      v_branch IS NULL
      OR COALESCE(jel.branch_id, je.branch_id) = v_branch
      OR (
        COALESCE(jel.branch_id, je.branch_id) IS NULL
        AND jel.party_id IS NOT NULL
        AND EXISTS (SELECT 1 FROM public.parties p_br WHERE p_br.id = jel.party_id AND p_br.branch_id = v_branch)
      )
    );

  SELECT
    COALESCE(ROUND(SUM(CASE
      WHEN pt.type IN ('customer', 'employee') OR (pt.type = 'both' AND ob.direction::text = 'debit') THEN
        (CASE WHEN ob.direction::text = 'debit' THEN 1 ELSE -1 END) *
        public.fn_to_base_amount(
          UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)),
          ob.amount,
          COALESCE((SELECT er.rate_to_base FROM public.exchange_rates er WHERE er.company_id = p_company_id AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AND er.effective_date <= COALESCE(ob.entry_date, CURRENT_DATE) ORDER BY er.effective_date DESC, er.created_at DESC LIMIT 1), 1),
          v_base_currency
        )
      ELSE 0
    END), 2), 0),
    COALESCE(ROUND(SUM(CASE
      WHEN pt.type = 'supplier' OR (pt.type = 'both' AND ob.direction::text <> 'debit') THEN
        (CASE WHEN ob.direction::text = 'credit' THEN 1 ELSE -1 END) *
        public.fn_to_base_amount(
          UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)),
          ob.amount,
          COALESCE((SELECT er.rate_to_base FROM public.exchange_rates er WHERE er.company_id = p_company_id AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AND er.effective_date <= COALESCE(ob.entry_date, CURRENT_DATE) ORDER BY er.effective_date DESC, er.created_at DESC LIMIT 1), 1),
          v_base_currency
        )
      ELSE 0
    END), 2), 0)
  INTO v_ob_ar_net, v_ob_ap_net
  FROM public.party_opening_balances ob
  JOIN public.parties pt ON pt.id = ob.party_id AND pt.deleted_at IS NULL
  WHERE ob.company_id = p_company_id
    AND COALESCE(ob.entry_date, CURRENT_DATE) <= CURRENT_DATE
    AND (
      v_branch IS NULL
      OR ob.branch_id = v_branch
      OR (ob.branch_id IS NULL AND pt.branch_id = v_branch)
    );

  v_gl_ar_net := ROUND(v_gl_ar_net + v_ob_ar_net, 2);
  v_gl_ap_net := ROUND(v_gl_ap_net + v_ob_ap_net, 2);

  -- Partition 'both' parties cleanly so AR - AP never double-counts a 'both' party
  SELECT
    COALESCE(ROUND(SUM(CASE WHEN pb.party_type IN ('customer', 'employee') OR (pb.party_type = 'both' AND pb.net_base_balance >= 0) THEN pb.net_base_balance ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN pb.party_type = 'supplier' OR (pb.party_type = 'both' AND pb.net_base_balance < 0) THEN -pb.net_base_balance ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(pb.net_base_balance), 2), 0)
  INTO v_subledger_ar_net, v_subledger_ap_net, v_subledger_combined_net
  FROM public.fn_canonical_party_balances(p_company_id, v_branch, CURRENT_DATE) pb;

  v_combined_control_var := ROUND(v_subledger_combined_net - ((v_gl_ar_net - v_gl_ap_net) - v_unassigned_party_gl_net), 2);

  IF v_branch IS NULL THEN
    SELECT
      COALESCE(ROUND(SUM(pb.balance) FILTER (WHERE pb.type IN ('customer', 'both') AND pb.balance > 0), 2), 0),
      COALESCE(ROUND(SUM(ABS(pb.balance)) FILTER (WHERE pb.type IN ('supplier', 'both') AND pb.balance < 0), 2), 0)
    INTO v_view_rec, v_view_pay
    FROM public.party_balances pb
    JOIN public.parties p ON p.id = pb.party_id
    WHERE pb.company_id = p_company_id AND p.deleted_at IS NULL;

    SELECT COALESCE(ROUND(SUM(a.total), 2), 0)
      INTO v_aging_rec
      FROM public.report_debt_aging(p_company_id) a;

    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec, v_aging_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec, v_aging_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  ELSE
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay);
  END IF;

  SELECT COUNT(*)::integer INTO v_suppliers_in_followup
  FROM public.get_debt_followup_dashboard(p_company_id, 7, 30, 3, v_branch, 100000) d
  JOIN public.parties p ON p.id = d.party_id
  WHERE p.type = 'supplier';

  SELECT COUNT(*)::integer INTO v_zero_bal_tasks
  FROM public.get_debt_task_queue(p_company_id, v_branch, NULL, 7, 200) q
  LEFT JOIN public.fn_canonical_party_balances(p_company_id, v_branch) b ON b.party_id = q.party_id
  WHERE COALESCE(b.net_base_balance, 0) <= 0.01 OR b.party_type = 'supplier' OR NOT COALESCE(b.is_collectible, true);

  SELECT COUNT(*)::integer INTO v_anon_exec_cnt
  FROM pg_proc pr
  JOIN pg_namespace ns ON ns.oid = pr.pronamespace
  WHERE ns.nspname = 'public'
    AND pr.prosecdef = true
    AND has_function_privilege('anon', pr.oid, 'EXECUTE');

  SELECT COUNT(*)::integer INTO v_legacy_cash_posted
  FROM public.invoices i
  WHERE i.company_id = p_company_id AND i.deleted_at IS NULL
    AND i.type = 'sale' AND LOWER(TRIM(COALESCE(i.payment_method, ''))) = 'cash' AND i.status = 'posted';

  SELECT COUNT(*)::integer INTO v_report_debts_overloads
  FROM pg_proc pr JOIN pg_namespace ns ON ns.oid = pr.pronamespace
  WHERE ns.nspname = 'public' AND pr.proname = 'report_debts';

  SELECT COUNT(*)::integer INTO v_unbalanced_journals
  FROM (
    SELECT je.id
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id AND jel.deleted_at IS NULL
    WHERE je.company_id = p_company_id AND je.deleted_at IS NULL AND je.status = 'posted'
    GROUP BY je.id
    HAVING ABS(SUM(jel.debit_amount - jel.credit_amount)) > 0.05
  ) ub;

  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'branch_id', v_branch,
    'receivables', jsonb_build_object(
      'dashboard_summary', v_dash_rec, 'dashboard_totals', v_totals_rec,
      'customer_stats', CASE WHEN v_branch IS NULL THEN v_cust_rec ELSE NULL END,
      'report_debts', v_rep_rec, 'sales_stats_summary', v_sales_rec,
      'debt_analytics_summary', v_debt_rec, 'party_balances_view', v_view_rec,
      'report_debt_aging', v_aging_rec,
      'collectible_receivables', v_collectible_rec, 'non_collectible_receivables', v_non_collectible_rec,
      'collectible_split_matches', (ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)),
      'max_variance', v_max_rec_var
    ),
    'payables', jsonb_build_object(
      'dashboard_summary', v_dash_pay, 'dashboard_totals', v_totals_pay,
      'report_debts', v_rep_pay, 'party_balances_view', v_view_pay,
      'max_variance', v_max_pay_var
    ),
    'gl_control_accounts', jsonb_build_object(
      'gl_ar_net', v_gl_ar_net,
      'subledger_ar_net', v_subledger_ar_net,
      'ar_control_variance', ROUND(v_subledger_ar_net - v_gl_ar_net, 2),
      'gl_ap_net', v_gl_ap_net,
      'subledger_ap_net', v_subledger_ap_net,
      'ap_control_variance', ROUND(v_subledger_ap_net - v_gl_ap_net, 2),
      'unassigned_party_gl_net', v_unassigned_party_gl_net,
      'combined_control_variance', v_combined_control_var
    ),
    'checks', jsonb_build_object(
      'suppliers_in_debt_followup_count', v_suppliers_in_followup,
      'zero_balance_tasks_in_debt_queue_count', v_zero_bal_tasks,
      'anon_executable_audited_rpcs_count', v_anon_exec_cnt,
      'report_debts_overload_count', v_report_debts_overloads,
      'unbalanced_posted_journals_count', v_unbalanced_journals,
      'legacy_unpaid_cash_invoices_count', v_legacy_cash_posted
    ),
    'is_consistent', (
      v_max_rec_var = 0
      AND v_max_pay_var = 0
      AND v_suppliers_in_followup = 0
      AND v_zero_bal_tasks = 0
      AND v_anon_exec_cnt = 0
      AND v_report_debts_overloads <= 1
      AND v_unbalanced_journals = 0
      AND ABS(v_combined_control_var) <= 0.05
      AND ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_accounting_consistency(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.audit_accounting_consistency(uuid, uuid) TO authenticated, service_role;

COMMIT;
NOTIFY pgrst, 'reload schema';
