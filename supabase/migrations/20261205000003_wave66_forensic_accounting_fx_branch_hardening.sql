-- ============================================================================
-- Wave 66: Forensic Accounting, FX Controls, Per-Branch Party Identities,
--          Fiscal Period Lockdown, Expense Single-Posting & Return Hardening
-- Date: 2026-12-05
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. COA & JE Immutability Helpers
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_get_account_id(p_company_id uuid, p_code text)
RETURNS uuid
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT a.id
  FROM public.accounts a
  WHERE a.company_id = p_company_id
    AND a.code = p_code
    AND a.deleted_at IS NULL
    AND COALESCE(a.is_active, true) = true
  ORDER BY COALESCE(a.allow_posting, true) DESC, a.created_at ASC
  LIMIT 1;
$function$;

CREATE OR REPLACE FUNCTION public.prevent_posted_journal_line_modification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_status text;
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    SELECT status INTO v_status FROM public.journal_entries WHERE id = OLD.journal_entry_id;
    IF v_status IN ('posted', 'reversed') THEN
      RAISE EXCEPTION 'Cannot modify lines of a % journal entry (Entry: %). Use reversal.', v_status, OLD.journal_entry_id
        USING ERRCODE = '23514';
    END IF;
  END IF;

  IF TG_OP = 'INSERT' THEN
    SELECT status INTO v_status FROM public.journal_entries WHERE id = NEW.journal_entry_id;
    IF v_status IN ('posted', 'reversed') THEN
      RAISE EXCEPTION 'Cannot add lines to a % journal entry (Entry: %). Use reversal.', v_status, NEW.journal_entry_id
        USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN CASE TG_OP WHEN 'DELETE' THEN OLD ELSE NEW END;
END;
$function$;

-- ============================================================================
-- 2. Strict FX Controls (All 14 Mandatory Rules)
-- ============================================================================
ALTER TABLE public.supported_currencies
  ADD COLUMN IF NOT EXISTS min_rate_to_base numeric(19,6),
  ADD COLUMN IF NOT EXISTS max_rate_to_base numeric(19,6),
  ADD COLUMN IF NOT EXISTS decimal_places smallint DEFAULT 2;

UPDATE public.supported_currencies
SET
  min_rate_to_base = COALESCE(min_rate_to_base, CASE UPPER(TRIM(code))
    WHEN 'SAR' THEN 1.000000
    WHEN 'YER' THEN 0.001000
    WHEN 'OMR' THEN 8.500000
    WHEN 'USD' THEN 3.500000
    WHEN 'AED' THEN 0.950000
    WHEN 'CNY' THEN 0.400000
    WHEN 'EUR' THEN 3.200000
    ELSE 0.000001
  END),
  max_rate_to_base = COALESCE(max_rate_to_base, CASE UPPER(TRIM(code))
    WHEN 'SAR' THEN 1.000000
    WHEN 'YER' THEN 0.010000
    WHEN 'OMR' THEN 11.000000
    WHEN 'USD' THEN 4.000000
    WHEN 'AED' THEN 1.100000
    WHEN 'CNY' THEN 0.700000
    WHEN 'EUR' THEN 5.000000
    ELSE 100000.000000
  END),
  decimal_places = COALESCE(decimal_places, CASE UPPER(TRIM(code))
    WHEN 'YER' THEN 0
    WHEN 'OMR' THEN 3
    ELSE 2
  END)
WHERE min_rate_to_base IS NULL OR max_rate_to_base IS NULL OR decimal_places IS NULL;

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
      RAISE EXCEPTION 'invalid_currency_rate: سعر صرف العملة الأساسية (%) يجب أن يساوي 1 (المُدخل: %)', v_base, p_exchange_rate
        USING ERRCODE = '23514';
    END IF;
    RETURN 1.0;
  END IF;

  IF p_exchange_rate IS NULL OR p_exchange_rate <= 0 THEN
    RAISE EXCEPTION 'invalid_currency_rate: لا يمكن أن يكون سعر الصرف صفراً أو سالباً للعملة %', v_curr
      USING ERRCODE = '23514';
  END IF;

  SELECT sc.min_rate_to_base, sc.max_rate_to_base
  INTO v_min, v_max
  FROM public.supported_currencies sc
  WHERE UPPER(TRIM(sc.code)) = v_curr
  LIMIT 1;

  v_min := COALESCE(v_min, CASE v_curr WHEN 'YER' THEN 0.001 WHEN 'OMR' THEN 8.5 WHEN 'USD' THEN 3.5 ELSE 0.000001 END);
  v_max := COALESCE(v_max, CASE v_curr WHEN 'YER' THEN 0.01  WHEN 'OMR' THEN 11.0 WHEN 'USD' THEN 4.0 ELSE 100000 END);

  IF p_exchange_rate < v_min OR p_exchange_rate > v_max THEN
    RAISE EXCEPTION 'invalid_currency_rate: سعر الصرف (%) للعملة % خارج النطاق المعتمد (% – %) أو مقلوب الاتجاه',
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
      IF ABS(p_exchange_rate - v_ref_rate) / v_ref_rate > 0.20 THEN
        RAISE EXCEPTION 'fx_outlier_requires_approval: سعر الصرف (%) للعملة % ينحرف بأكثر من 20%% عن السعر المعتمد (%)',
          p_exchange_rate, v_curr, v_ref_rate
          USING ERRCODE = '23514';
      END IF;
    END IF;
  END IF;

  RETURN p_exchange_rate;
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
  v_rate numeric;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.currency_code IS NOT DISTINCT FROM NEW.currency_code
       AND OLD.exchange_rate IS NOT DISTINCT FROM NEW.exchange_rate THEN
      RETURN NEW;
    END IF;
  END IF;

  IF TG_TABLE_NAME = 'exchange_rates' THEN
    v_rate := COALESCE(NEW.rate_to_base, 0);
    v_tx_date := COALESCE(NEW.effective_date, CURRENT_DATE);
    PERFORM public.fn_validate_currency_rate(NEW.company_id, NEW.currency_code, v_rate, v_tx_date);
    RETURN NEW;
  END IF;

  IF TG_TABLE_NAME = 'invoices' THEN
    IF TG_OP = 'UPDATE' AND OLD.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
       AND current_setting('app.updating_sales_invoice', true) IS DISTINCT FROM 'true'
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

DROP TRIGGER IF EXISTS trg_guard_currency_inversion_expenses ON public.expenses;
CREATE TRIGGER trg_guard_currency_inversion_expenses
  BEFORE INSERT OR UPDATE ON public.expenses
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_guard_currency_inversion();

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

DROP TRIGGER IF EXISTS trg_guard_exchange_rates_validation ON public.exchange_rates;
CREATE TRIGGER trg_guard_exchange_rates_validation
  BEFORE INSERT OR UPDATE ON public.exchange_rates
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_guard_exchange_rates_validation();

-- ============================================================================
-- 3. Canonical Party Balances — Historical GL Parity + p_as_of_date + Strict Branch
-- ============================================================================
DROP FUNCTION IF EXISTS public.fn_canonical_party_balances(uuid, uuid);
DROP FUNCTION IF EXISTS public.fn_canonical_party_currency_balances(uuid, uuid);

CREATE OR REPLACE FUNCTION public.fn_canonical_party_currency_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_as_of_date date DEFAULT NULL::date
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
  v_as_of date := COALESCE(p_as_of_date, '9999-12-31'::date);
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
  WITH ar_ap_accounts AS (
    SELECT a.id
    FROM public.accounts a
    WHERE a.company_id = p_company_id
      AND a.deleted_at IS NULL
      AND (
        a.code LIKE '1100%'
        OR a.code LIKE '1121%'
        OR a.code LIKE '121%'
        OR a.code LIKE 'MZ-121%'
        OR a.code LIKE '2100%'
        OR a.code LIKE '231%'
        OR a.code LIKE 'MZ-231%'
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
      SUM(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0)) AS hist_base_bal,
      COUNT(*)::integer AS tx_count,
      MAX(je.entry_date) AS last_date
    FROM public.journal_entry_lines jel
    JOIN ar_ap_accounts a ON a.id = jel.account_id
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND je.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.entry_date <= v_as_of
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (
        v_target_branch IS NULL
        OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch
        OR (
          COALESCE(jel.branch_id, je.branch_id) IS NULL
          AND EXISTS (
            SELECT 1 FROM public.parties p_br
            WHERE p_br.id = jel.party_id AND p_br.branch_id = v_target_branch
          )
        )
      )
    GROUP BY
      jel.party_id,
      UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency))
  ),
  opening_by_cur AS (
    SELECT
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
      SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END) AS cur_bal,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_base_currency THEN
            CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END
          ELSE
            (CASE WHEN ob.direction = 'debit' THEN 1 ELSE -1 END) *
            public.fn_to_base_amount(
              UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)),
              ob.amount,
              COALESCE(
                (SELECT er.rate_to_base FROM public.exchange_rates er
                 WHERE er.company_id = p_company_id
                   AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
                   AND er.effective_date <= COALESCE(ob.entry_date, CURRENT_DATE)
                 ORDER BY er.effective_date DESC, er.created_at DESC
                 LIMIT 1),
                1
              ),
              v_base_currency
            )
        END
      ) AS hist_base_bal
    FROM public.party_opening_balances ob
    WHERE ob.company_id = p_company_id
      AND COALESCE(ob.entry_date, CURRENT_DATE) <= v_as_of
      AND (
        v_target_branch IS NULL
        OR ob.branch_id = v_target_branch
        OR (
          ob.branch_id IS NULL
          AND EXISTS (
            SELECT 1 FROM public.parties p_br
            WHERE p_br.id = ob.party_id AND p_br.branch_id = v_target_branch
          )
        )
      )
    GROUP BY
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
  ),
  merged AS (
    SELECT
      COALESCE(j.party_id, o.party_id) AS pid,
      COALESCE(j.cur, o.cur) AS cur,
      ROUND(COALESCE(j.cur_bal, 0) + COALESCE(o.cur_bal, 0), 2)::numeric(14,2) AS raw_bal,
      ROUND(COALESCE(j.hist_base_bal, 0) + COALESCE(o.hist_base_bal, 0), 4)::numeric AS base_bal,
      COALESCE(j.tx_count, 0)::integer AS tx_count,
      j.last_date
    FROM journal_by_cur j
    FULL OUTER JOIN opening_by_cur o
      ON o.party_id = j.party_id AND o.cur = j.cur
  )
  SELECT
    p.id AS party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    m.cur::text AS currency_code,
    m.raw_bal AS currency_balance,
    m.base_bal AS base_balance,
    m.tx_count AS transaction_count,
    m.last_date AS last_activity_date
  FROM public.parties p
  JOIN merged m ON m.pid = p.id
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (v_target_branch IS NULL OR p.branch_id = v_target_branch);
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_canonical_party_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_as_of_date date DEFAULT NULL::date
)
RETURNS TABLE(
  party_id uuid,
  party_type text,
  is_collectible boolean,
  net_base_balance numeric,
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
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  RETURN QUERY
  WITH per_cur AS (
    SELECT *
    FROM public.fn_canonical_party_currency_balances(p_company_id, v_target_branch, p_as_of_date)
  ),
  agg AS (
    SELECT
      c.party_id,
      ROUND(COALESCE(SUM(c.base_balance), 0), 2)::numeric(14,2) AS net_bal,
      COALESCE(SUM(c.transaction_count), 0)::integer AS tx_count,
      MAX(c.last_activity_date) AS last_date
    FROM per_cur c
    GROUP BY c.party_id
  )
  SELECT
    p.id AS party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    COALESCE(a.net_bal, 0.00)::numeric(14,2) AS net_base_balance,
    COALESCE(a.tx_count, 0)::integer AS transaction_count,
    a.last_date AS last_activity_date
  FROM public.parties p
  LEFT JOIN agg a ON a.party_id = p.id
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (v_target_branch IS NULL OR p.branch_id = v_target_branch);
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid, date) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.fn_canonical_party_balances(uuid, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_balances(uuid, uuid, date) TO authenticated, service_role;

-- Align party_balances view with historical GL base_balance (0.00 variance vs fn_canonical_party_balances & GL)
CREATE OR REPLACE VIEW public.party_balances
WITH (security_invoker = true)
AS
WITH party_accts AS (
  SELECT a.id, a.company_id
  FROM public.accounts a
  WHERE a.deleted_at IS NULL
    AND (
      a.code LIKE '1100%'
      OR a.code LIKE '1121%'
      OR a.code LIKE '121%'
      OR a.code LIKE 'MZ-121%'
      OR a.code LIKE '2100%'
      OR a.code LIKE '231%'
      OR a.code LIKE 'MZ-231%'
    )
),
company_base AS (
  SELECT c.id AS company_id,
         UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')) AS base_currency
  FROM public.companies c
),
journal_base AS (
  SELECT
    jel.party_id,
    jel.company_id,
    SUM(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0)) AS bal
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN party_accts pa ON pa.id = jel.account_id AND pa.company_id = jel.company_id
  WHERE jel.deleted_at IS NULL
    AND jel.party_id IS NOT NULL
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
  GROUP BY jel.party_id, jel.company_id
),
opening_base AS (
  SELECT
    ob.party_id,
    ob.company_id,
    SUM(
      CASE
        WHEN UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) = COALESCE(cb.base_currency, 'SAR') THEN
          CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END
        ELSE
          (CASE WHEN ob.direction::text = 'debit' THEN 1 ELSE -1 END) *
          public.fn_to_base_amount(
            UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))),
            ob.amount,
            COALESCE(
              (SELECT er.rate_to_base FROM public.exchange_rates er
               WHERE er.company_id = ob.company_id
                 AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
                 AND er.effective_date <= COALESCE(ob.entry_date, CURRENT_DATE)
               ORDER BY er.effective_date DESC, er.created_at DESC
               LIMIT 1),
              1
            ),
            COALESCE(cb.base_currency, 'SAR')
          )
      END
    ) AS bal
  FROM public.party_opening_balances ob
  LEFT JOIN company_base cb ON cb.company_id = ob.company_id
  GROUP BY ob.party_id, ob.company_id
),
combined AS (
  SELECT party_id, company_id, bal FROM journal_base
  UNION ALL
  SELECT party_id, company_id, bal FROM opening_base
),
valued AS (
  SELECT party_id, company_id, ROUND(SUM(bal), 2)::numeric(14,2) AS balance
  FROM combined
  GROUP BY party_id, company_id
)
SELECT
  p.id AS party_id,
  p.company_id,
  p.type::text AS type,
  COALESCE(v.balance, 0.00)::numeric(14,2) AS balance
FROM public.parties p
LEFT JOIN valued v ON v.party_id = p.id AND v.company_id = p.company_id
WHERE p.deleted_at IS NULL;

GRANT SELECT ON public.party_balances TO authenticated, service_role;

-- ============================================================================
-- 4. Guard YER cost_price on invoice_items & Harden fn_auto_post_invoice_journal
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_guard_invoice_item_currency_mismatch()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_inv RECORD;
  v_prod RECORD;
  v_unit_sar numeric;
BEGIN
  IF current_setting('app.skip_currency_guard', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE'
     AND NEW.unit_price IS NOT DISTINCT FROM OLD.unit_price
     AND NEW.cost_price IS NOT DISTINCT FROM OLD.cost_price THEN
    RETURN NEW;
  END IF;

  IF NEW.product_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT inv.type, inv.currency_code, inv.exchange_rate, inv.invoice_number
  INTO v_inv
  FROM public.invoices inv
  WHERE inv.id = NEW.invoice_id;

  IF NOT FOUND OR v_inv.type NOT IN ('sale', 'sale_return', 'purchase', 'purchase_return') THEN
    RETURN NEW;
  END IF;

  SELECT p.sku, p.sale_price, p.cost_price
  INTO v_prod
  FROM public.products p
  WHERE p.id = NEW.product_id;

  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  -- Guard cost_price (always stored in base currency SAR) against foreign-scaled YER costs!
  IF COALESCE(NEW.cost_price, 0) >= 1000 THEN
    IF (COALESCE(v_prod.cost_price, 0) > 0 AND NEW.cost_price >= v_prod.cost_price * 20)
       OR (COALESCE(v_prod.sale_price, 0) >= 10 AND NEW.cost_price >= v_prod.sale_price * 20) THEN
      RAISE EXCEPTION 'cost_currency_mismatch: تكلفة الصنف (%) تبدو مسجلة بعملة أجنبية (YER) بدل العملة الأساسية (فاتورة %).',
        NEW.cost_price, COALESCE(v_inv.invoice_number, NEW.invoice_id::text)
        USING ERRCODE = '23514';
    END IF;
  END IF;

  IF v_inv.type NOT IN ('sale', 'sale_return') OR COALESCE(NEW.unit_price, 0) <= 0
     OR COALESCE(v_prod.sale_price, 0) < 10 OR COALESCE(v_prod.sku, '') = '1012347' THEN
    RETURN NEW;
  END IF;

  IF COALESCE(v_inv.currency_code, 'SAR') = 'SAR'
     AND NEW.unit_price >= (v_prod.sale_price * 50)
     AND NEW.unit_price >= 5000 THEN
    RAISE EXCEPTION 'تضارب عملة محتمل: سعر الوحدة (%) أكبر بـ 50 ضعفاً من سعر البيع المرجعي (% ر.س) على فاتورة بعملة SAR (فاتورة %).',
      NEW.unit_price, v_prod.sale_price, COALESCE(v_inv.invoice_number, NEW.invoice_id::text)
      USING ERRCODE = '23514';
  END IF;

  IF v_inv.currency_code = 'YER'
     AND COALESCE(v_inv.exchange_rate, 0) > 0
     AND v_inv.exchange_rate < 0.05 THEN
    v_unit_sar := NEW.unit_price * v_inv.exchange_rate;
    IF v_unit_sar <= (v_prod.sale_price / 20.0) THEN
      RAISE EXCEPTION 'تضارب عملة محتمل: سعر الوحدة (% يمني ≈ % ر.س) أقل بكثير من السعر المرجعي (% ر.س) على فاتورة YER (فاتورة %).',
        NEW.unit_price, ROUND(v_unit_sar, 2), v_prod.sale_price, COALESCE(v_inv.invoice_number, NEW.invoice_id::text)
        USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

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
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_base_net_amount numeric(18,4);
  v_base_net_receivable numeric(18,4);
  v_base_tax numeric(18,4);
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
    IF new.deleted_at IS NOT NULL OR NOT (new.status = ANY(v_postable_statuses)) THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_reversal',
        'قيد عكسي لإلغاء/حذف فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN new;
    END IF;

    v_needs_repost := (
      new.total_amount IS DISTINCT FROM old.total_amount OR
      new.tax_amount IS DISTINCT FROM old.tax_amount OR
      new.discount_amount IS DISTINCT FROM old.discount_amount OR
      new.advance_payment IS DISTINCT FROM old.advance_payment OR
      (new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') AND new.paid_amount IS DISTINCT FROM old.paid_amount) OR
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

  -- Defensive YER-cost protection: if legacy/imported YER line stores YER cost_price, convert or use catalog SAR cost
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

  IF new.payment_method = 'cash' AND (new.paid_amount IS NULL OR new.paid_amount = 0) THEN
    v_base_paid := v_base_net_receivable;
  ELSIF new.payment_method = 'credit' THEN
    v_base_paid := LEAST(GREATEST(COALESCE(new.advance_payment, 0), 0), v_base_net_receivable);
  ELSE
    v_base_paid := LEAST(COALESCE(new.paid_amount, 0), v_base_net_receivable);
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

  -- Strict cash/credit separation: never dump a cash invoice into AR 1100!
  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل للفاتورة %', COALESCE(new.invoice_number, new.id::text);
  END IF;

  IF new.type IN ('sale_return','return_sale','purchase_return','return_purchase') AND new.payment_method = 'credit' THEN
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0 THEN
    v_base_paid := 0; v_base_unpaid := v_base_net_receivable;
    v_doc_paid := 0; v_doc_unpaid := v_doc_total;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.type = 'sale' THEN
    IF v_acc_revenue IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id;
    END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id;
    END IF;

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

-- ============================================================================
-- 5. Eliminate Expense Double-Posting (ERR-002)
-- ============================================================================
ALTER TABLE public.expenses
  ADD COLUMN IF NOT EXISTS payment_account_id uuid REFERENCES public.accounts(id);

CREATE OR REPLACE FUNCTION public.fn_auto_post_expense_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_je_id uuid;
  v_exp_acc_id uuid;
  v_cash_acc_id uuid;
  v_base_amount numeric;
  v_needs_repost boolean := false;
  v_already_posted boolean;
  v_fy_id uuid;
  v_base_currency text := 'SAR';
BEGIN
  IF current_setting('app.voiding_expense', true) = 'true' THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id,
      ARRAY['expense'],
      'expense_reversal',
      'قيد عكسي لحذف مصروف ' || COALESCE(OLD.voucher_number, OLD.description, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()),
      OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR new.status NOT IN ('posted', 'paid') THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        ARRAY['expense'],
        'expense_reversal',
        'قيد عكسي لإلغاء/حذف مصروف ' || COALESCE(NEW.voucher_number, NEW.description, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN NEW;
    END IF;

    v_needs_repost := (
      new.amount IS DISTINCT FROM old.amount OR
      new.category_id IS DISTINCT FROM old.category_id OR
      new.expense_date IS DISTINCT FROM old.expense_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.payment_method IS DISTINCT FROM old.payment_method OR
      new.payment_account_id IS DISTINCT FROM old.payment_account_id OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        ARRAY['expense'],
        'expense_reversal',
        'قيد عكسي لتعديل مصروف ' || COALESCE(NEW.voucher_number, NEW.description, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
    END IF;
  END IF;

  IF new.status NOT IN ('posted', 'paid') OR new.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = 'expense'
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN
    RETURN NEW;
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies c
  WHERE c.id = new.company_id
  LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT ec.account_id INTO v_exp_acc_id
  FROM public.expense_categories ec
  JOIN public.accounts a ON a.id = ec.account_id
  WHERE ec.id = new.category_id AND ec.deleted_at IS NULL
    AND a.company_id = new.company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;

  IF v_exp_acc_id IS NULL THEN
    SELECT id INTO v_exp_acc_id
    FROM public.accounts
    WHERE company_id = new.company_id AND type = 'expense'
      AND code NOT LIKE '51%' AND code NOT LIKE 'MZ-5%' AND code NOT LIKE '312%' AND code NOT LIKE 'MZ-312%'
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code = '5600' THEN 0 WHEN code = '5300' THEN 1 WHEN code = '5200' THEN 2 ELSE 3 END, code ASC LIMIT 1;
  END IF;

  IF new.payment_account_id IS NOT NULL THEN
    SELECT id INTO v_cash_acc_id
    FROM public.accounts
    WHERE id = new.payment_account_id AND company_id = new.company_id
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL;
  END IF;

  IF v_cash_acc_id IS NULL AND new.payment_method IN ('network', 'card', 'bank', 'bank_transfer', 'pos') THEN
    SELECT id INTO v_cash_acc_id
    FROM public.accounts
    WHERE company_id = new.company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  END IF;

  IF v_cash_acc_id IS NULL THEN
    v_cash_acc_id := COALESCE(
      public.fn_get_default_cash_account(new.company_id, new.currency_code),
      fn_get_account_id(new.company_id, '1010-01'),
      fn_get_account_id(new.company_id, '101001')
    );
  END IF;

  IF v_cash_acc_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE id = v_cash_acc_id AND company_id = new.company_id
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
  ) THEN
    v_cash_acc_id := NULL;
  END IF;

  IF v_cash_acc_id IS NULL THEN
    SELECT id INTO v_cash_acc_id
    FROM public.accounts
    WHERE company_id = new.company_id AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  END IF;

  IF v_exp_acc_id IS NULL OR v_cash_acc_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: تعذر العثور على حساب المصروف أو الخزينة/البنك القابل للترحيل للمصروف %',
      COALESCE(new.voucher_number, new.id::text);
  END IF;

  v_base_amount := ROUND(public.fn_to_base_amount(new.currency_code, new.amount, new.exchange_rate, v_base_currency), 2);
  IF COALESCE(v_base_amount, 0) <= 0 THEN
    RAISE EXCEPTION 'invalid_amount: قيمة المصروف الأساسية غير صالحة (%)' , v_base_amount USING ERRCODE = '23514';
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = new.company_id
    AND COALESCE(is_closed, false) = false
    AND new.expense_date BETWEEN start_date AND end_date
  ORDER BY start_date DESC LIMIT 1;

  IF v_fy_id IS NULL THEN
    RAISE EXCEPTION 'fiscal_year_closed: تاريخ المصروف (%) يقع خارج سنة مالية مفتوحة', new.expense_date;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    new.company_id, new.branch_id, v_fy_id, new.expense_date, 'expense', new.id,
    'ترحيل تلقائي - مصروف ' || COALESCE(new.voucher_number, new.description, ''),
    'draft', COALESCE(new.updated_by, new.created_by, auth.uid())
  ) RETURNING id INTO v_je_id;

  INSERT INTO public.journal_entry_lines (
    journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
    foreign_amount, currency_code, exchange_rate, description
  ) VALUES (
    v_je_id, v_exp_acc_id, new.company_id, new.branch_id, v_base_amount, 0,
    new.amount, COALESCE(new.currency_code, v_base_currency), COALESCE(new.exchange_rate, 1),
    COALESCE(new.description, 'مصروف')
  );

  INSERT INTO public.journal_entry_lines (
    journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
    foreign_amount, currency_code, exchange_rate, description
  ) VALUES (
    v_je_id, v_cash_acc_id, new.company_id, new.branch_id, 0, v_base_amount,
    new.amount, COALESCE(new.currency_code, v_base_currency), COALESCE(new.exchange_rate, 1),
    'صرف مصروف - ' || COALESCE(new.voucher_number, '')
  );

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  RETURN NEW;
END;
$function$;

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
  v_expense_id uuid;
  v_voucher_number text;
  v_idempotency_key text;
  v_category_id uuid;
  v_amount numeric;
  v_base_amount numeric;
  v_currency_code text;
  v_exchange_rate numeric;
  v_date date;
  v_description text;
  v_payment_method text;
  v_branch_id uuid;
  v_fiscal_year_id uuid;
  v_cash_account_id uuid;
  v_explicit_acc_raw text;
  v_expense_account_id uuid;
  v_entry_id uuid;
  v_raw_cat text;
  v_raw_branch text;
  v_raw_amount text;
  v_existing_id uuid;
  v_existing_voucher text;
  v_existing_amount numeric;
  v_existing_je_id uuid;
  v_max_voucher bigint;
BEGIN
  IF p_company_id IS NULL THEN
    RAISE EXCEPTION 'company_id_required: معرف المنشأة مطلوب';
  END IF;
  IF v_uid IS NULL OR (NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  )) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية تسجيل مصروف' USING ERRCODE = '42501';
  END IF;

  v_raw_branch := TRIM(COALESCE(p_data->>'branch_id', ''));
  IF v_raw_branch <> '' AND v_raw_branch ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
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
        'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted', 'is_duplicate', true
      );
    END IF;
  END IF;

  SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount
  FROM public.expenses
  WHERE company_id = p_company_id AND category_id = v_category_id AND amount = v_amount
    AND currency_code = v_currency_code AND expense_date = v_date AND description = v_description
    AND created_at >= NOW() - INTERVAL '15 seconds' AND deleted_at IS NULL
  ORDER BY created_at DESC LIMIT 1;
  IF v_existing_id IS NOT NULL THEN
    SELECT id INTO v_existing_je_id FROM public.journal_entries
    WHERE reference_id = v_existing_id AND reference_type = 'expense' AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
    LIMIT 1;
    RETURN jsonb_build_object(
      'id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount,
      'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted', 'is_duplicate', true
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
  END IF;
  IF v_cash_account_id IS NULL AND v_payment_method IN ('bank', 'bank_transfer', 'transfer', 'card', 'network', 'pos') THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%' OR (type = 'asset' AND (name_ar LIKE '%بنك%' OR name_ar LIKE '%مصرف%' OR name_en ILIKE '%bank%')))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN currency_code = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_cash_account_id IS NULL THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '101%' OR code LIKE '1101%' OR (type = 'asset' AND (name_ar LIKE '%صندوق%' OR name_ar LIKE '%نقد%' OR name_ar LIKE '%كاش%')) OR (type = 'asset' AND name_en ILIKE '%cash%'))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN currency_code = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_expense_account_id IS NULL OR v_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: تعذر العثور على حساب المصروف أو حساب الخزينة/البنك القابل للترحيل';
  END IF;

  -- Single Source of Posting: insert with payment_account_id so trg_auto_post_expense_journal creates ONE JE!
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
    RAISE EXCEPTION 'auto_post_failed: لم يتم إنشاء القيد المحاسبي للمصروف %', v_voucher_number;
  END IF;

  BEGIN
    PERFORM public.audit_write('expense_committed', 'expenses', v_expense_id, p_company_id,
      jsonb_build_object('amount', v_amount, 'base_amount', v_base_amount, 'voucher_number', v_voucher_number, 'journal_entry_id', v_entry_id));
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  RETURN jsonb_build_object(
    'id', v_expense_id, 'voucher_number', v_voucher_number, 'amount', v_amount,
    'base_amount', v_base_amount, 'journal_entry_id', v_entry_id, 'status', 'posted', 'is_duplicate', false
  );
END;
$function$;

-- ============================================================================
-- 6. Section 9 — Strict Per-Branch Customer & Supplier Accounting Identities
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.party_entities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  display_name text NOT NULL,
  entity_type text NOT NULL CHECK (entity_type IN ('customer', 'supplier', 'both', 'employee')),
  phone text,
  tax_number text,
  notes text,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz
);

ALTER TABLE public.party_entities ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "allow_select_party_entities" ON public.party_entities;
CREATE POLICY "allow_select_party_entities" ON public.party_entities
  FOR SELECT TO authenticated
  USING (
    deleted_at IS NULL
    AND (public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = party_entities.company_id
    ))
  );

DROP POLICY IF EXISTS "allow_write_party_entities" ON public.party_entities;
CREATE POLICY "allow_write_party_entities" ON public.party_entities
  FOR ALL TO authenticated
  USING (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = party_entities.company_id
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
    )
  )
  WITH CHECK (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = party_entities.company_id
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
    )
  );

ALTER TABLE public.parties
  ADD COLUMN IF NOT EXISTS entity_id uuid REFERENCES public.party_entities(id),
  ADD COLUMN IF NOT EXISTS account_id uuid REFERENCES public.accounts(id);

CREATE INDEX IF NOT EXISTS idx_parties_entity_branch
  ON public.parties(company_id, entity_id, branch_id)
  WHERE deleted_at IS NULL;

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

  -- Require branch_id for ALL active party types on INSERT or when branch_id is touched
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

  IF NEW.branch_id IS NOT NULL AND (
    TG_OP = 'INSERT'
    OR NEW.name IS DISTINCT FROM OLD.name
    OR NEW.phone IS DISTINCT FROM OLD.phone
    OR NEW.tax_number IS DISTINCT FROM OLD.tax_number
    OR NEW.branch_id IS DISTINCT FROM OLD.branch_id
    OR NEW.entity_id IS DISTINCT FROM OLD.entity_id
  ) THEN
    IF EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND p.type = NEW.type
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
        AND p.type = NEW.type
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
        AND p.type = NEW.type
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
        AND p.type = NEW.type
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

DROP TRIGGER IF EXISTS trg_parties_enforce_branch_and_uniqueness ON public.parties;
CREATE TRIGGER trg_parties_enforce_branch_and_uniqueness
  BEFORE INSERT OR UPDATE ON public.parties
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_parties_enforce_branch_and_uniqueness();

CREATE OR REPLACE FUNCTION public.fn_create_party_branch_identity(
  p_company_id uuid,
  p_branch_id uuid,
  p_name text,
  p_type text,
  p_entity_id uuid DEFAULT NULL::uuid,
  p_phone text DEFAULT NULL::text,
  p_tax_number text DEFAULT NULL::text,
  p_account_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_entity_id uuid := p_entity_id;
  v_branch_id uuid;
  v_account_id uuid := p_account_id;
  v_party public.parties%ROWTYPE;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_branch_id IS NULL THEN
    RAISE EXCEPTION 'branch_required: يجب تحديد الفرع لإنشاء هوية محاسبية مستقلة';
  END IF;

  IF v_entity_id IS NULL THEN
    INSERT INTO public.party_entities (company_id, display_name, entity_type, phone, tax_number, created_by)
    VALUES (p_company_id, TRIM(p_name), p_type, NULLIF(TRIM(COALESCE(p_phone, '')), ''), NULLIF(TRIM(COALESCE(p_tax_number, '')), ''), auth.uid())
    RETURNING id INTO v_entity_id;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM public.party_entities WHERE id = v_entity_id AND company_id = p_company_id AND deleted_at IS NULL) THEN
      RAISE EXCEPTION 'tenant_violation: الكيان العام غير موجود في هذه الشركة';
    END IF;
  END IF;

  IF v_account_id IS NULL THEN
    v_account_id := CASE WHEN p_type = 'supplier' THEN public.fn_get_account_id(p_company_id, '2100') ELSE public.fn_get_account_id(p_company_id, '1100') END;
  ELSE
    PERFORM public.assert_account_belongs_to_company(v_account_id, p_company_id, 'p_account_id');
  END IF;

  INSERT INTO public.parties (
    company_id, branch_id, entity_id, account_id, name, type, phone, tax_number, status
  )
  VALUES (
    p_company_id, v_branch_id, v_entity_id, v_account_id, TRIM(p_name), p_type,
    NULLIF(TRIM(COALESCE(p_phone, '')), ''), NULLIF(TRIM(COALESCE(p_tax_number, '')), ''), 'active'
  )
  RETURNING * INTO v_party;

  RETURN to_jsonb(v_party);
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_create_party_branch_identity(uuid, uuid, text, text, uuid, text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_create_party_branch_identity(uuid, uuid, text, text, uuid, text, text, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.fn_enforce_doc_party_branch_isolation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_party_branch uuid;
BEGIN
  IF current_setting('app.interbranch_settlement', true) = 'true'
     OR current_setting('app.merging_party', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF NEW.party_id IS NULL OR NEW.branch_id IS NULL OR NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE'
     AND OLD.party_id IS NOT DISTINCT FROM NEW.party_id
     AND OLD.branch_id IS NOT DISTINCT FROM NEW.branch_id THEN
    RETURN NEW;
  END IF;

  SELECT p.branch_id INTO v_party_branch
  FROM public.parties p
  WHERE p.id = NEW.party_id AND p.company_id = NEW.company_id;

  IF v_party_branch IS NOT NULL AND v_party_branch IS DISTINCT FROM NEW.branch_id THEN
    RAISE EXCEPTION 'branch_isolation_violation: لا يمكن تسجيل مستند في فرع لطرف مسجل في فرع آخر — يجب استخدام هوية الطرف المستقلة داخل هذا الفرع'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_enforce_invoice_party_branch ON public.invoices;
CREATE TRIGGER trg_enforce_invoice_party_branch
  BEFORE INSERT OR UPDATE ON public.invoices
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_enforce_doc_party_branch_isolation();

DROP TRIGGER IF EXISTS trg_enforce_payment_party_branch ON public.payments;
CREATE TRIGGER trg_enforce_payment_party_branch
  BEFORE INSERT OR UPDATE ON public.payments
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_enforce_doc_party_branch_isolation();

-- ============================================================================
-- 7. Fiscal Periods (Monthly/Quarterly) & Closed-Period Lockdown (ERR-008)
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.fiscal_periods (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  fiscal_year_id uuid NOT NULL REFERENCES public.fiscal_years(id) ON DELETE RESTRICT,
  name text NOT NULL,
  start_date date NOT NULL,
  end_date date NOT NULL,
  is_closed boolean NOT NULL DEFAULT false,
  closed_at timestamptz,
  closed_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_fiscal_period_dates CHECK (end_date >= start_date)
);

ALTER TABLE public.fiscal_periods ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "allow_select_fiscal_periods" ON public.fiscal_periods;
CREATE POLICY "allow_select_fiscal_periods" ON public.fiscal_periods
  FOR SELECT TO authenticated
  USING (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = fiscal_periods.company_id
    )
  );

DROP POLICY IF EXISTS "allow_write_fiscal_periods" ON public.fiscal_periods;
CREATE POLICY "allow_write_fiscal_periods" ON public.fiscal_periods
  FOR ALL TO authenticated
  USING (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = fiscal_periods.company_id
        AND ucr.role IN ('owner', 'admin')
    )
  )
  WITH CHECK (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = fiscal_periods.company_id
        AND ucr.role IN ('owner', 'admin')
    )
  );

CREATE OR REPLACE FUNCTION public.fn_assert_open_accounting_period(
  p_company_id uuid,
  p_date date,
  p_fiscal_year_id uuid DEFAULT NULL::uuid
)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_fy RECORD;
BEGIN
  IF p_company_id IS NULL OR p_date IS NULL THEN
    RETURN;
  END IF;

  IF p_fiscal_year_id IS NOT NULL THEN
    SELECT id, is_closed INTO v_fy
    FROM public.fiscal_years
    WHERE id = p_fiscal_year_id AND company_id = p_company_id
    LIMIT 1;
    IF FOUND AND COALESCE(v_fy.is_closed, false) = true THEN
      RAISE EXCEPTION 'fiscal_year_closed: لا يمكن الترحيل إلى سنة مالية مقفلة (%)' , p_date USING ERRCODE = '23514';
    END IF;
  END IF;

  SELECT id, is_closed INTO v_fy
  FROM public.fiscal_years
  WHERE company_id = p_company_id
    AND p_date BETWEEN start_date AND end_date
  ORDER BY start_date DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_year_missing: التاريخ (%) يقع خارج نطاق أي سنة مالية معرفة للشركة', p_date USING ERRCODE = '23514';
  END IF;

  IF COALESCE(v_fy.is_closed, false) = true THEN
    RAISE EXCEPTION 'fiscal_year_closed: لا يمكن الترحيل في سنة مالية مقفلة (التاريخ: %)', p_date USING ERRCODE = '23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.fiscal_periods fp
    WHERE fp.company_id = p_company_id
      AND fp.is_closed = true
      AND p_date BETWEEN fp.start_date AND fp.end_date
  ) THEN
    RAISE EXCEPTION 'fiscal_period_closed: لا يمكن الترحيل في فترة محاسبية مقفلة (التاريخ: %)', p_date USING ERRCODE = '23514';
  END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.prevent_invoice_in_closed_fiscal_year()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF NEW.deleted_at IS NOT NULL OR NEW.status IN ('draft', 'void', 'cancelled') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.issue_date IS NOT DISTINCT FROM NEW.issue_date
     AND OLD.fiscal_year_id IS NOT DISTINCT FROM NEW.fiscal_year_id
     AND OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;
  PERFORM public.fn_assert_open_accounting_period(NEW.company_id, COALESCE(NEW.issue_date, CURRENT_DATE), NEW.fiscal_year_id);
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_prevent_invoice_closed_fiscal ON public.invoices;
CREATE TRIGGER trg_prevent_invoice_closed_fiscal
  BEFORE INSERT OR UPDATE ON public.invoices
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_invoice_in_closed_fiscal_year();

CREATE OR REPLACE FUNCTION public.prevent_journal_entry_in_closed_fiscal_year()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF current_setting('app.closing_fiscal_year', true) = 'true'
     AND NEW.reference_type = 'fiscal_year_closing' THEN
    RETURN NEW;
  END IF;
  IF current_setting('app.reversing_doc', true) = 'true' THEN
    RETURN NEW;
  END IF;
  IF NEW.deleted_at IS NOT NULL OR NEW.status = 'draft' THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.status = 'posted' AND NEW.status = 'posted'
     AND OLD.entry_date IS NOT DISTINCT FROM NEW.entry_date
     AND OLD.fiscal_year_id IS NOT DISTINCT FROM NEW.fiscal_year_id THEN
    RETURN NEW;
  END IF;
  PERFORM public.fn_assert_open_accounting_period(NEW.company_id, COALESCE(NEW.entry_date, CURRENT_DATE), NEW.fiscal_year_id);
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.prevent_payment_or_expense_in_closed_period()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_doc_date date;
BEGIN
  IF NEW.deleted_at IS NOT NULL OR COALESCE(NEW.status, 'posted') IN ('draft', 'void', 'cancelled') THEN
    RETURN NEW;
  END IF;
  v_doc_date := CASE WHEN TG_TABLE_NAME = 'payments' THEN COALESCE(NEW.payment_date, CURRENT_DATE) ELSE COALESCE(NEW.expense_date, CURRENT_DATE) END;
  IF TG_OP = 'UPDATE' AND OLD.status IS NOT DISTINCT FROM NEW.status THEN
    IF TG_TABLE_NAME = 'payments' AND OLD.payment_date IS NOT DISTINCT FROM NEW.payment_date THEN RETURN NEW; END IF;
    IF TG_TABLE_NAME = 'expenses' AND OLD.expense_date IS NOT DISTINCT FROM NEW.expense_date THEN RETURN NEW; END IF;
  END IF;
  PERFORM public.fn_assert_open_accounting_period(NEW.company_id, v_doc_date, NULL);
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_prevent_payment_closed_fiscal ON public.payments;
CREATE TRIGGER trg_prevent_payment_closed_fiscal
  BEFORE INSERT OR UPDATE ON public.payments
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_payment_or_expense_in_closed_period();

DROP TRIGGER IF EXISTS trg_prevent_expense_closed_fiscal ON public.expenses;
CREATE TRIGGER trg_prevent_expense_closed_fiscal
  BEFORE INSERT OR UPDATE ON public.expenses
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_payment_or_expense_in_closed_period();

DROP TRIGGER IF EXISTS trg_guard_fiscal_years_lockdown ON public.fiscal_years;
CREATE TRIGGER trg_guard_fiscal_years_lockdown
  BEFORE INSERT OR UPDATE OR DELETE ON public.fiscal_years
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_guard_fiscal_years_lockdown();

-- Per-branch independent closing in fn_close_fiscal_year
CREATE OR REPLACE FUNCTION public.fn_close_fiscal_year(
  p_fiscal_year_id uuid,
  p_created_by uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_fy RECORD;
  v_company_id uuid;
  v_default_branch_id uuid;
  v_base_currency text;
  v_retained_earnings_account RECORD;
  v_br RECORD;
  v_je_id uuid;
  v_je_ids uuid[] := '{}';
  v_rev_cur RECORD;
  v_exp_cur RECORD;
  v_br_rev numeric := 0;
  v_br_exp numeric := 0;
  v_br_net numeric := 0;
  v_total_rev numeric := 0;
  v_total_exp numeric := 0;
  v_net_income numeric := 0;
  v_line_count int := 0;
  v_next_fy_id uuid;
  v_next_year_name text;
  v_next_start_date date;
  v_next_end_date date;
  v_current_user_id uuid;
BEGIN
  SELECT * INTO v_fy FROM public.fiscal_years WHERE id = p_fiscal_year_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_year_not_found: السنة المالية غير موجودة';
  END IF;

  v_company_id := v_fy.company_id;
  PERFORM public.fn_assert_company_access(v_company_id);

  IF NOT (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = auth.uid() AND ucr.company_id = v_company_id AND ucr.role = 'owner'
    )
  ) THEN
    RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية: إغلاق السنة المالية مقتصر على المالك (owner)' USING ERRCODE = '42501';
  END IF;

  IF v_fy.is_closed THEN
    RAISE EXCEPTION 'fiscal_year_already_closed: هذه السنة المالية مقفلة مسبقاً في تاريخ %', v_fy.closed_at;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.journal_entries je
    WHERE je.company_id = v_company_id AND je.status = 'draft' AND je.deleted_at IS NULL
      AND je.entry_date BETWEEN v_fy.start_date AND v_fy.end_date
  ) THEN
    RAISE EXCEPTION 'unposted_drafts_exist: توجد قيود مسودة غير مرحّلة ضمن السنة المالية — يجب ترحيلها أو إلغاؤها قبل الإقفال';
  END IF;

  SELECT COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR') INTO v_base_currency
  FROM public.companies WHERE id = v_company_id;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT * INTO v_retained_earnings_account
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '3200' AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'retained_earnings_account_missing: لم يتم العثور على حساب الأرباح المبقاة (3200)';
  END IF;

  SELECT id INTO v_default_branch_id FROM public.branches
  WHERE company_id = v_company_id ORDER BY is_main DESC, created_at ASC LIMIT 1;
  v_current_user_id := COALESCE(p_created_by, auth.uid());

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.closing_fiscal_year', 'true', true);

  FOR v_br IN
    SELECT DISTINCT COALESCE(jel.branch_id, je.branch_id, v_default_branch_id) AS branch_id
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN public.accounts a ON a.id = jel.account_id
    WHERE je.company_id = v_company_id
      AND je.entry_date BETWEEN v_fy.start_date AND v_fy.end_date
      AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
      AND a.type IN ('revenue', 'expense')
      AND COALESCE(je.reference_type, '') NOT IN ('fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing')
  LOOP
    v_br_rev := 0;
    v_br_exp := 0;
    v_line_count := 0;

    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, description,
      reference_type, reference_id, status, created_by
    )
    VALUES (
      v_company_id, v_br.branch_id, v_fy.id, v_fy.end_date,
      'قيد إقفال السنة المالية ' || v_fy.name || ' - فرع ' || COALESCE((SELECT name FROM public.branches WHERE id = v_br.branch_id), ''),
      'fiscal_year_closing', v_fy.id, 'draft', v_current_user_id
    )
    RETURNING id INTO v_je_id;

    FOR v_rev_cur IN
      SELECT jel.account_id, a.name_ar, SUM(jel.credit_amount - jel.debit_amount) AS net_credit
      FROM public.journal_entry_lines jel
      JOIN public.journal_entries je ON je.id = jel.journal_entry_id
      JOIN public.accounts a ON a.id = jel.account_id
      WHERE je.company_id = v_company_id
        AND je.entry_date BETWEEN v_fy.start_date AND v_fy.end_date
        AND COALESCE(jel.branch_id, je.branch_id, v_default_branch_id) = v_br.branch_id
        AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
        AND a.type = 'revenue' AND je.id <> v_je_id
        AND COALESCE(je.reference_type, '') NOT IN ('fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing')
      GROUP BY jel.account_id, a.name_ar
      HAVING SUM(jel.credit_amount - jel.debit_amount) <> 0
    LOOP
      v_br_rev := v_br_rev + v_rev_cur.net_credit;
      v_line_count := v_line_count + 1;
      INSERT INTO public.journal_entry_lines (
        journal_entry_id, account_id, branch_id, company_id,
        debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
      ) VALUES (
        v_je_id, v_rev_cur.account_id, v_br.branch_id, v_company_id,
        CASE WHEN v_rev_cur.net_credit > 0 THEN v_rev_cur.net_credit ELSE 0 END,
        CASE WHEN v_rev_cur.net_credit < 0 THEN ABS(v_rev_cur.net_credit) ELSE 0 END,
        'إقفال إيراد: ' || v_rev_cur.name_ar, v_base_currency, 1, 0
      );
    END LOOP;

    FOR v_exp_cur IN
      SELECT jel.account_id, a.name_ar, SUM(jel.debit_amount - jel.credit_amount) AS net_debit
      FROM public.journal_entry_lines jel
      JOIN public.journal_entries je ON je.id = jel.journal_entry_id
      JOIN public.accounts a ON a.id = jel.account_id
      WHERE je.company_id = v_company_id
        AND je.entry_date BETWEEN v_fy.start_date AND v_fy.end_date
        AND COALESCE(jel.branch_id, je.branch_id, v_default_branch_id) = v_br.branch_id
        AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
        AND a.type = 'expense' AND je.id <> v_je_id
        AND COALESCE(je.reference_type, '') NOT IN ('fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing')
      GROUP BY jel.account_id, a.name_ar
      HAVING SUM(jel.debit_amount - jel.credit_amount) <> 0
    LOOP
      v_br_exp := v_br_exp + v_exp_cur.net_debit;
      v_line_count := v_line_count + 1;
      INSERT INTO public.journal_entry_lines (
        journal_entry_id, account_id, branch_id, company_id,
        debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
      ) VALUES (
        v_je_id, v_exp_cur.account_id, v_br.branch_id, v_company_id,
        CASE WHEN v_exp_cur.net_debit < 0 THEN ABS(v_exp_cur.net_debit) ELSE 0 END,
        CASE WHEN v_exp_cur.net_debit > 0 THEN v_exp_cur.net_debit ELSE 0 END,
        'إقفال مصروف: ' || v_exp_cur.name_ar, v_base_currency, 1, 0
      );
    END LOOP;

    v_br_net := v_br_rev - v_br_exp;
    IF v_br_net <> 0 THEN
      INSERT INTO public.journal_entry_lines (
        journal_entry_id, account_id, branch_id, company_id,
        debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
      ) VALUES (
        v_je_id, v_retained_earnings_account.id, v_br.branch_id, v_company_id,
        CASE WHEN v_br_net < 0 THEN ABS(v_br_net) ELSE 0 END,
        CASE WHEN v_br_net > 0 THEN v_br_net ELSE 0 END,
        'ترحيل صافي نتيجة السنة المالية ' || v_fy.name, v_base_currency, 1, 0
      );
      v_line_count := v_line_count + 1;
    END IF;

    IF v_line_count > 0 THEN
      UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
      v_je_ids := v_je_ids || v_je_id;
    ELSE
      UPDATE public.journal_entries SET status = 'void', deleted_at = NOW() WHERE id = v_je_id;
    END IF;

    v_total_rev := v_total_rev + v_br_rev;
    v_total_exp := v_total_exp + v_br_exp;
  END LOOP;

  v_net_income := v_total_rev - v_total_exp;

  UPDATE public.fiscal_years
  SET is_closed = true, closed_at = NOW(), updated_at = NOW()
  WHERE id = v_fy.id;

  v_next_year_name := 'سنة ' || (to_char(v_fy.end_date + INTERVAL '1 day', 'YYYY')) || ' المالية';
  v_next_start_date := v_fy.end_date + INTERVAL '1 day';
  v_next_end_date := (v_fy.end_date + INTERVAL '1 day' + INTERVAL '1 year' - INTERVAL '1 day')::date;

  SELECT id INTO v_next_fy_id FROM public.fiscal_years
  WHERE company_id = v_company_id AND start_date = v_next_start_date;
  IF v_next_fy_id IS NULL THEN
    INSERT INTO public.fiscal_years (company_id, name, start_date, end_date, is_closed)
    VALUES (v_company_id, v_next_year_name, v_next_start_date, v_next_end_date, false)
    RETURNING id INTO v_next_fy_id;
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'closed_fiscal_year_id', v_fy.id,
    'closing_journal_entry_ids', v_je_ids,
    'total_revenues', v_total_rev,
    'total_expenses', v_total_exp,
    'net_income', v_net_income,
    'next_fiscal_year_id', v_next_fy_id
  );
END;
$function$;

-- ============================================================================
-- 8. Bonds, Overdraft Guard, Employee Support, Returns & Opening Balances
-- ============================================================================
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
  v_already_posted boolean;
  v_party_type text;
  v_reference_type text;
  v_base_amount numeric;
  v_needs_repost boolean := false;
  v_party_line_desc text;
  v_linked_inv_number text := NULL;
  v_rev_type text;
  v_fiscal_year_id uuid;
  v_bond_ref_types text[] := ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher'];
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_rev_type := CASE WHEN OLD.type = 'receipt' THEN 'receipt_bond_reversal' WHEN OLD.type = 'transfer' THEN 'transfer_bond_reversal' ELSE 'payment_bond_reversal' END;
    PERFORM public.fn_reverse_journal_entries(
      OLD.id, v_bond_ref_types, v_rev_type,
      'قيد عكسي لحذف سند ' || COALESCE(OLD.payment_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()), OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF current_setting('app.voiding_payment', true) = 'true'
       OR current_setting('app.merging_party', true) = 'true' THEN
      RETURN new;
    END IF;

    v_rev_type := CASE WHEN COALESCE(new.type, old.type) = 'receipt' THEN 'receipt_bond_reversal' WHEN COALESCE(new.type, old.type) = 'transfer' THEN 'transfer_bond_reversal' ELSE 'payment_bond_reversal' END;

    IF new.deleted_at IS NOT NULL OR new.status <> 'posted' THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id, v_bond_ref_types, v_rev_type,
        'قيد عكسي لإلغاء/حذف سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()), NEW.company_id
      );
      RETURN new;
    END IF;

    v_needs_repost := (
      new.branch_id IS DISTINCT FROM old.branch_id OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.account_id IS DISTINCT FROM old.account_id OR
      new.counterparty_account_id IS DISTINCT FROM old.counterparty_account_id OR
      new.type IS DISTINCT FROM old.type OR
      new.payment_date IS DISTINCT FROM old.payment_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.amount IS DISTINCT FROM old.amount OR
      new.deleted_at IS DISTINCT FROM old.deleted_at
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id, v_bond_ref_types, v_rev_type,
        'قيد عكسي لتعديل سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()), NEW.company_id
      );
    END IF;
  END IF;

  IF new.status <> 'posted' OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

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
    RAISE EXCEPTION 'auto_post_failed: السند % بدون حساب (خزينة/بنك)', new.payment_number;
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

  SELECT type INTO v_party_type FROM public.parties WHERE id = new.party_id;
  IF v_party_type IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد طرف للسند % - party_id % غير موجود', new.payment_number, new.party_id;
  END IF;

  v_acc_ar  := fn_get_account_id(new.company_id, '1100');
  v_acc_ap  := fn_get_account_id(new.company_id, '2100');
  v_acc_emp := COALESCE(fn_get_account_id(new.company_id, '1150'), v_acc_ar);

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
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف من خزينة - ' || COALESCE(new.payment_number,''), NULL);
    END IF;

  ELSIF v_party_type = 'supplier' OR (v_party_type = 'both' AND new.type IN ('disbursement', 'payment')) THEN
    IF v_acc_ap IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AP(2100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type IN ('disbursement', 'payment') THEN 'payment_bond' ELSE 'receipt_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type IN ('disbursement', 'payment') THEN 'سند صرف لمورد ' ELSE 'سند قبض من مورد ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type IN ('disbursement', 'payment') THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف - ' || COALESCE(new.payment_number,''), NULL);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض من مورد - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    END IF;
  ELSE
    RAISE EXCEPTION 'auto_post_failed: نوع الطرف غير معروف (%) للسند %', v_party_type, new.payment_number;
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  RETURN new;
END;
$function$;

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
  v_effective_rate numeric;
  v_currency text;
  v_base_currency text;
  v_inv_currency text;
  v_inv_number text;
  v_inv_branch uuid;
  v_inv_total numeric;
  v_inv_doc_total numeric;
  v_inv_paid numeric;
  v_inv_doc_paid numeric;
  v_inv_doc_remaining numeric;
  v_remaining numeric;
  v_prop_base numeric;
  v_alloc_amount numeric := 0;
  v_final_inv_status text := NULL;
  v_final_inv_paid numeric := NULL;
  v_final_inv_remaining_base numeric := NULL;
  v_final_inv_remaining_doc numeric := NULL;
  v_final_description text;
  v_uid uuid := auth.uid();
  v_dr_account uuid;
  v_cr_account uuid;
  v_clean_idem text := NULLIF(btrim(p_idempotency_key), '');
  v_comm_amount numeric := COALESCE(p_commission_amount, 0);
  v_comm_payment_id uuid;
  v_cash_bal numeric := 0;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'access_denied: يتطلب تسجيل الدخول' USING ERRCODE = '42501';
  END IF;

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid
      AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية إنشاء سند مالي' USING ERRCODE = '42501';
  END IF;

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('financial_bond:' || p_company_id::text || ':' || v_clean_idem));
    SELECT p.id, p.payment_number, p.amount, p.exchange_rate, p.currency_code
    INTO v_existing_payment
    FROM public.payments p
    WHERE p.company_id = p_company_id
      AND p.idempotency_key = v_clean_idem
      AND p.deleted_at IS NULL
    LIMIT 1;

    IF FOUND THEN
      SELECT je.id INTO v_journal_id
      FROM public.journal_entries je
      WHERE je.reference_id = v_existing_payment.id AND je.deleted_at IS NULL AND je.reversed_by_je_id IS NULL
      LIMIT 1;

      RETURN jsonb_build_object(
        'id', v_existing_payment.id,
        'payment_id', v_existing_payment.id,
        'payment_number', v_existing_payment.payment_number,
        'journal_id', v_journal_id,
        'base_amount', public.fn_to_base_amount(v_existing_payment.currency_code, v_existing_payment.amount, v_existing_payment.exchange_rate),
        'foreign_amount', v_existing_payment.amount,
        'exchange_rate', v_existing_payment.exchange_rate,
        'status', 'success',
        'idempotent_replay', true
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
    v_counterparty_account_id := p_counterparty_id;
  ELSIF p_counterparty_type = 'account' THEN
    PERFORM public.assert_account_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (account)');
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

  -- Overdraft guard for cash/bank disbursements & transfers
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
    'status', 'success'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) TO authenticated, service_role;

-- Harden process_sales_return: branch isolation, idempotency, unlinked authorization, strict line-membership
DROP FUNCTION IF EXISTS public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid);

CREATE OR REPLACE FUNCTION public.process_sales_return(
  p_invoice_id uuid,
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
        'branch_id', v_existing_ret.branch_id, 'idempotent_replay', true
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

    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, v_branch_id);
    v_effective_currency := UPPER(TRIM(COALESCE(v_orig_currency, p_currency_code, 'SAR')));
    v_effective_rate     := COALESCE(v_orig_rate, p_exchange_rate, 1);
  ELSE
    IF NOT public.is_super_admin() AND NOT EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = v_effective_user AND ucr.company_id = v_effective_company
        AND ucr.role IN ('owner', 'admin', 'manager')
    ) THEN
      RAISE EXCEPTION 'access_denied: المرتجع غير المرتبط بفاتورة أصلية يتطلب صلاحية المدير أو المالك' USING ERRCODE = '42501';
    END IF;
    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, NULL);
    v_effective_currency := UPPER(TRIM(COALESCE(p_currency_code, 'SAR')));
    v_effective_rate     := public.fn_validate_currency_rate(v_effective_company, v_effective_currency, p_exchange_rate, p_issue_date);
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
        v_unit_sar := v_item.unit_price * v_effective_rate;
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
          AND ret_inv.status NOT IN ('void', 'cancelled')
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
  v_base_total    := ROUND(v_doc_total * v_effective_rate, 2);
  v_base_subtotal := v_base_total;

  INSERT INTO public.invoices (
    company_id, invoice_number, type, status, party_id,
    issue_date, due_date,
    subtotal_document_amount, total_document_amount,
    total_amount, subtotal, tax_amount, discount_amount,
    notes, payment_method, currency_code, exchange_rate,
    reference_invoice_id, return_reason, branch_id, created_by, idempotency_key
  ) VALUES (
    v_effective_company, v_invoice_number, 'sale_return', 'draft', v_effective_party,
    p_issue_date, p_issue_date,
    0, 0, 0, 0, 0, 0,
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
      v_item_cost := ROUND(v_item.unit_price * v_effective_rate * 0.80, 4);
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
    'exchange_rate', v_effective_rate, 'branch_id', v_branch_id
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid, text) TO authenticated, service_role;

-- Harden commit_purchase_return: inherit original FX rate, single JE via trigger, branch & item guards, idempotency
DROP FUNCTION IF EXISTS public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid);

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
  v_uid                  uuid := COALESCE(auth.uid(), p_user_id);
  v_branch_id            uuid;
  v_invoice_id           uuid;
  v_invoice_number       text;
  v_journal_id           uuid;
  v_currency             text;
  v_eff_rate             numeric;
  v_doc_subtotal         numeric(18,2) := 0;
  v_doc_total            numeric(18,2) := 0;
  v_base_subtotal        numeric(18,2) := 0;
  v_base_total           numeric(18,2) := 0;
  v_primary_wh_id        uuid;
  v_item_wh_id           uuid;
  v_item                 jsonb;
  v_product              RECORD;
  v_avail_qty            numeric;
  v_orig_inv             RECORD;
  v_clean_idem           text := NULLIF(btrim(p_idempotency_key), '');
  v_existing_ret         RECORD;
  v_issue_date           date := COALESCE(p_issue_date, CURRENT_DATE);
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('purchase_return:' || p_company_id::text || ':' || v_clean_idem));
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code
    INTO v_existing_ret
    FROM public.invoices
    WHERE company_id = p_company_id AND idempotency_key = v_clean_idem AND deleted_at IS NULL
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing_ret.id, 'invoice_number', v_existing_ret.invoice_number,
        'total_base', v_existing_ret.total_amount, 'total_document_amount', v_existing_ret.total_document_amount,
        'currency', v_existing_ret.currency_code, 'status', 'posted', 'idempotent_replay', true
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
    v_branch_id := public.fn_resolve_authorized_branch(p_company_id, COALESCE(p_branch_id, v_orig_inv.branch_id));
    v_currency := UPPER(TRIM(COALESCE(NULLIF(v_orig_inv.currency_code, ''), 'SAR')));
    v_eff_rate := COALESCE(v_orig_inv.exchange_rate, 1);
  ELSE
    v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
    v_eff_rate := public.fn_validate_currency_rate(p_company_id, v_currency, p_exchange_rate, v_issue_date);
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
    issue_date, notes, status, currency_code, exchange_rate,
    subtotal_document_amount, total_document_amount,
    subtotal, tax_amount, total_amount, created_by, return_reason,
    reference_invoice_id, idempotency_key
  ) VALUES (
    p_company_id, v_branch_id, 'purchase_return', v_invoice_number, p_supplier_id,
    v_issue_date, p_notes, 'draft', v_currency, v_eff_rate,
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
      IF NOT EXISTS (SELECT 1 FROM public.warehouses WHERE id = v_item_wh_id AND company_id = p_company_id AND deleted_at IS NULL) THEN
        v_item_wh_id := v_primary_wh_id;
      END IF;
    ELSE
      v_item_wh_id := v_primary_wh_id;
    END IF;

    DECLARE
      v_qty            numeric := (v_item->>'quantity')::numeric;
      v_unit_cost      numeric := COALESCE((v_item->>'unit_cost')::numeric, v_product.purchase_price, 0);
      v_unit_cost_base numeric := ROUND(v_unit_cost * v_eff_rate, 4);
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
          RAISE EXCEPTION 'invalid_return_item: المنتج "%" غير موجود في فاتورة الشراء الأصلية', v_product.name_ar
            USING ERRCODE = '23514';
        END IF;

        SELECT COALESCE(SUM(ret_ii.quantity), 0) INTO v_prev_returned
        FROM public.invoices ret_inv
        JOIN public.invoice_items ret_ii ON ret_ii.invoice_id = ret_inv.id
        WHERE ret_inv.reference_invoice_id = p_reference_invoice_id
          AND ret_inv.type = 'purchase_return'
          AND ret_inv.status NOT IN ('void', 'cancelled')
          AND ret_inv.deleted_at IS NULL
          AND ret_ii.product_id = v_product.id;

        IF (v_qty + v_prev_returned) > v_orig_qty THEN
          RAISE EXCEPTION 'كمية الإرجاع المطلوبة (%) تتجاوز الكمية المتبقية القابلة للإرجاع (%) للمنتج "%"',
            v_qty, GREATEST(0, v_orig_qty - v_prev_returned), v_product.name_ar;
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
  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_subtotal := v_base_total;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  -- Posting status transition triggers fn_auto_post_invoice_journal ONCE cleanly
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
    'journal_id', v_journal_id, 'status', 'posted'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date) TO authenticated, service_role;

-- Atomic Opening Balance RPC (prevents client direct upsert desyncing GL vs subledger)
CREATE OR REPLACE FUNCTION public.upsert_party_opening_balance_v1(
  p_company_id uuid,
  p_party_id uuid,
  p_amount numeric,
  p_currency_code text DEFAULT 'SAR'::text,
  p_direction text DEFAULT 'debit'::text,
  p_entry_date date DEFAULT CURRENT_DATE,
  p_notes text DEFAULT NULL::text,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_party RECORD;
  v_branch_id uuid;
  v_curr text;
  v_dir text;
  v_ob_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'accountant', 'manager')
  ) THEN
    RAISE EXCEPTION 'access_denied: تعديل الرصيد الافتتاحي متاح للمحاسبين والمديرين فقط' USING ERRCODE = '42501';
  END IF;

  IF COALESCE(p_amount, 0) < 0 THEN
    RAISE EXCEPTION 'invalid_amount: الرصيد الافتتاحي لا يمكن أن يكون سالباً';
  END IF;

  SELECT * INTO v_party FROM public.parties
  WHERE id = p_party_id AND company_id = p_company_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'party_not_found: الطرف غير موجود';
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, COALESCE(p_branch_id, v_party.branch_id));
  IF v_party.branch_id IS NOT NULL AND v_branch_id IS NOT NULL AND v_party.branch_id IS DISTINCT FROM v_branch_id THEN
    RAISE EXCEPTION 'branch_isolation_violation: فرع الرصيد الافتتاحي لا يطابق فرع الطرف';
  END IF;

  v_curr := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  v_dir := LOWER(TRIM(COALESCE(NULLIF(p_direction, ''), 'debit')));
  IF v_dir NOT IN ('debit', 'credit') THEN
    RAISE EXCEPTION 'invalid_direction: اتجاه الرصيد الافتتاحي يجب أن يكون debit أو credit';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
    WHERE je.company_id = p_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
      AND jel.party_id = p_party_id
      AND je.reference_type IN ('opening', 'opening_balance', 'opening_parties')
      AND COALESCE(je.description, '') NOT LIKE '%ترحيل إقفال%'
  ) THEN
    RAISE EXCEPTION 'duplicate_opening_balance: يوجد قيد رصيد افتتاحي مرحّل مسبقاً لهذا الطرف — استخدم قيد تسوية محاسبي بدل التكرار';
  END IF;

  SELECT id INTO v_ob_id FROM public.party_opening_balances
  WHERE company_id = p_company_id AND party_id = p_party_id AND UPPER(TRIM(currency_code)) = v_curr
  LIMIT 1;

  IF v_ob_id IS NOT NULL THEN
    UPDATE public.party_opening_balances
    SET amount = p_amount, direction = v_dir, entry_date = COALESCE(p_entry_date, entry_date, CURRENT_DATE),
        notes = p_notes, branch_id = COALESCE(v_branch_id, branch_id), updated_at = now()
    WHERE id = v_ob_id;
  ELSE
    INSERT INTO public.party_opening_balances (
      company_id, party_id, branch_id, currency_code, amount, direction, entry_date, notes, created_by
    ) VALUES (
      p_company_id, p_party_id, v_branch_id, v_curr, p_amount, v_dir, COALESCE(p_entry_date, CURRENT_DATE), p_notes, v_uid
    ) RETURNING id INTO v_ob_id;
  END IF;

  RETURN jsonb_build_object('id', v_ob_id, 'party_id', p_party_id, 'currency_code', v_curr, 'amount', p_amount, 'direction', v_dir);
END;
$function$;

REVOKE ALL ON FUNCTION public.upsert_party_opening_balance_v1(uuid, uuid, numeric, text, text, date, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_party_opening_balance_v1(uuid, uuid, numeric, text, text, date, text, uuid) TO authenticated, service_role;

-- ============================================================================
-- 9. Fix FX Revaluation & Currency Diffs Report (ERR-013)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_revalue_foreign_currency(
  p_company_id uuid,
  p_account_id uuid,
  p_closing_rate numeric,
  p_operator text DEFAULT 'multiply',
  p_period_date date DEFAULT CURRENT_DATE,
  p_created_by uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc RECORD;
  v_branch_id uuid;
  v_fiscal_year_id uuid;
  v_base_currency text;
  v_cur_base_balance numeric := 0;
  v_cur_foreign_balance numeric := 0;
  v_target_base_balance numeric := 0;
  v_diff numeric := 0;
  v_gain_account_id uuid;
  v_loss_account_id uuid;
  v_je_id uuid;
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
  IF v_acc.currency_code IS NULL OR UPPER(TRIM(v_acc.currency_code)) = v_base_currency THEN
    RAISE EXCEPTION 'base_currency_account: لا يمكن إعادة تقييم حساب بالعملة الأساسية (%)', v_base_currency;
  END IF;

  SELECT
    COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0),
    COALESCE(SUM(
      CASE
        WHEN COALESCE(je.reference_type, '') = 'fx_revaluation' THEN 0
        WHEN jel.debit_amount >= jel.credit_amount THEN ABS(COALESCE(jel.foreign_amount, 0))
        ELSE -ABS(COALESCE(jel.foreign_amount, 0))
      END
    ), 0)
  INTO v_cur_base_balance, v_cur_foreign_balance
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE jel.account_id = p_account_id
    AND je.company_id = p_company_id
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND jel.deleted_at IS NULL
    AND je.entry_date <= p_period_date
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%');

  IF v_cur_foreign_balance = 0 THEN
    RETURN jsonb_build_object('success', false, 'message', 'رصيد الحساب بالعملة الأجنبية يساوي صفر.', 'difference', 0);
  END IF;

  IF p_operator = 'divide' THEN
    v_target_base_balance := ROUND(
      v_cur_foreign_balance / (CASE WHEN p_closing_rate < 1 THEN 1.0 / p_closing_rate ELSE p_closing_rate END), 2
    );
  ELSE
    v_target_base_balance := ROUND(v_cur_foreign_balance * p_closing_rate, 2);
  END IF;

  v_diff := v_target_base_balance - v_cur_base_balance;
  IF ROUND(v_diff, 2) = 0 THEN
    RETURN jsonb_build_object(
      'success', true, 'message', 'الرصيد الدفتري مطابق تماماً لسعر الصرف الحالي.', 'difference', 0,
      'current_base_balance', v_cur_base_balance, 'foreign_balance', v_cur_foreign_balance
    );
  END IF;

  v_gain_account_id := public.fn_get_account_id(p_company_id, '4400');
  v_loss_account_id := public.fn_get_account_id(p_company_id, '5800');
  IF v_gain_account_id IS NULL OR v_loss_account_id IS NULL THEN
    RAISE EXCEPTION 'fx_accounts_missing: يرجى التأكد من وجود حسابات فروق التقييم 4400 و 5800';
  END IF;

  SELECT id INTO v_branch_id FROM public.branches WHERE company_id = p_company_id ORDER BY is_main DESC, created_at ASC LIMIT 1;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_date, description,
    reference_type, reference_id, status, created_by
  )
  VALUES (
    p_company_id, v_branch_id, v_fiscal_year_id, p_period_date,
    'إعادة تقييم فروق عملة لحساب ' || v_acc.name_ar || ' بسعر ' || p_closing_rate || ' ' || v_acc.currency_code,
    'fx_revaluation', p_account_id, 'draft', v_current_user_id
  )
  RETURNING id INTO v_je_id;

  IF v_diff > 0 THEN
    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, branch_id, company_id,
      debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
    ) VALUES
      (v_je_id, p_account_id, v_branch_id, p_company_id, v_diff, 0, 'فروق تقييم موجبة: ' || v_acc.name_ar, v_base_currency, 1, 0),
      (v_je_id, v_gain_account_id, v_branch_id, p_company_id, 0, v_diff, 'أرباح تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0);
  ELSE
    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, branch_id, company_id,
      debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
    ) VALUES
      (v_je_id, v_loss_account_id, v_branch_id, p_company_id, ABS(v_diff), 0, 'خسائر تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0),
      (v_je_id, p_account_id, v_branch_id, p_company_id, 0, ABS(v_diff), 'فروق تقييم سالبة: ' || v_acc.name_ar, v_base_currency, 1, 0);
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  RETURN jsonb_build_object(
    'success', true, 'journal_entry_id', v_je_id, 'foreign_balance', v_cur_foreign_balance,
    'previous_base_balance', v_cur_base_balance, 'new_base_balance', v_target_base_balance, 'difference', v_diff
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_currency_diffs_report(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE (
  id uuid,
  name text,
  currency_code text,
  balance numeric,
  unrealized_gain numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_base_currency text;
  v_branch uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR') INTO v_base_currency
  FROM public.companies c WHERE c.id = p_company_id LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  RETURN QUERY
  WITH latest_rates AS (
    SELECT DISTINCT ON (er.currency_code) er.currency_code, er.rate_to_base
    FROM public.exchange_rates er
    WHERE er.company_id = p_company_id
    ORDER BY er.currency_code, er.effective_date DESC NULLS LAST, er.created_at DESC NULLS LAST
  ),
  foreign_accounts AS (
    SELECT a.id, a.name_ar, a.currency_code
    FROM public.accounts a
    WHERE a.company_id = p_company_id AND a.deleted_at IS NULL
      AND a.currency_code IS NOT NULL AND UPPER(TRIM(a.currency_code)) <> UPPER(TRIM(v_base_currency))
  ),
  line_aggs AS (
    SELECT
      jel.account_id,
      SUM(
        CASE
          WHEN COALESCE(je.reference_type, '') = 'fx_revaluation' THEN 0
          ELSE
            (CASE WHEN COALESCE(jel.debit_amount, 0) >= COALESCE(jel.credit_amount, 0) THEN 1 ELSE -1 END) *
            CASE
              WHEN COALESCE(jel.foreign_amount, 0) > 0 THEN jel.foreign_amount
              WHEN COALESCE(jel.exchange_rate, 1) > 0 AND COALESCE(jel.exchange_rate, 1) <> 1 THEN
                public.fn_from_base_amount(fa.currency_code, ABS(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0)), jel.exchange_rate)
              ELSE ABS(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0))
            END
        END
      ) AS foreign_balance,
      SUM(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0)) AS book_value_base
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN foreign_accounts fa ON fa.id = jel.account_id
    WHERE jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (v_branch IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_branch)
    GROUP BY jel.account_id
  )
  SELECT
    fa.id,
    fa.name_ar AS name,
    fa.currency_code,
    COALESCE(la.foreign_balance, 0)::numeric(14,2) AS balance,
    CASE
      WHEN lr.rate_to_base IS NOT NULL AND lr.rate_to_base > 0 THEN
        ROUND(
          (CASE WHEN COALESCE(la.foreign_balance, 0) >= 0
            THEN public.fn_to_base_amount(fa.currency_code, COALESCE(la.foreign_balance, 0), lr.rate_to_base, v_base_currency)
            ELSE -public.fn_to_base_amount(fa.currency_code, ABS(COALESCE(la.foreign_balance, 0)), lr.rate_to_base, v_base_currency)
          END) - COALESCE(la.book_value_base, 0),
          2
        )
      ELSE 0::numeric
    END AS unrealized_gain
  FROM foreign_accounts fa
  LEFT JOIN line_aggs la ON la.account_id = fa.id
  LEFT JOIN latest_rates lr ON lr.currency_code = fa.currency_code
  ORDER BY fa.currency_code, fa.name_ar;
END;
$function$;

COMMIT;
NOTIFY pgrst, 'reload schema';
