-- Wave 61: Strict Customer Branch Isolation (Additive, non-destructive)
-- 1. Backfill legacy branch_id IS NULL customers to فرع وائل النظاري (and fallback main branch for any other company)
-- 2. Enforce branch_id IS NOT NULL for active type='customer' records via guarded trigger + CHECK constraint
-- 3. Tighten fn_canonical_party_currency_balances, fn_canonical_party_balances, get_customer_credit_analytics_v1
-- 4. Add branch-scoped RPCs: get_party_balances_by_branch_json, get_party_currencies_by_branch_json, get_party_statement_v2

-- ============================================================================
-- 1A. Backfill legacy NULL-branch customers
-- ============================================================================
UPDATE public.parties
SET branch_id = 'd8771318-20f8-4260-9ac6-e40c3378a5e1'::uuid,
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'::uuid
  AND deleted_at IS NULL
  AND type = 'customer'
  AND branch_id IS NULL;

UPDATE public.parties p
SET branch_id = (
      SELECT b.id
      FROM public.branches b
      WHERE b.company_id = p.company_id
      ORDER BY b.is_main DESC, b.created_at ASC
      LIMIT 1
    ),
    updated_at = NOW()
WHERE p.deleted_at IS NULL
  AND p.type = 'customer'
  AND p.branch_id IS NULL;

-- ============================================================================
-- 1B. Enforce branch_id IS NOT NULL for active customers
-- ============================================================================
CREATE OR REPLACE FUNCTION public.trg_parties_enforce_customer_branch()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF NEW.deleted_at IS NULL AND NEW.type = 'customer' AND NEW.branch_id IS NULL THEN
    IF v_uid IS NOT NULL THEN
      SELECT ucr.branch_id
      INTO NEW.branch_id
      FROM public.user_company_roles ucr
      WHERE ucr.user_id = v_uid
        AND ucr.company_id = NEW.company_id
        AND ucr.branch_id IS NOT NULL
      LIMIT 1;
    END IF;

    IF NEW.branch_id IS NULL THEN
      SELECT b.id
      INTO NEW.branch_id
      FROM public.branches b
      WHERE b.company_id = NEW.company_id
        AND b.status = 'active'
      ORDER BY b.is_main DESC, b.created_at ASC
      LIMIT 1;
    END IF;

    IF NEW.branch_id IS NULL THEN
      RAISE EXCEPTION 'يجب تحديد الفرع عند إضافة أو تعديل عميل'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.trg_parties_enforce_customer_branch() FROM PUBLIC, anon;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname = 'trg_parties_enforce_customer_branch_biu'
      AND tgrelid = 'public.parties'::regclass
  ) THEN
    CREATE TRIGGER trg_parties_enforce_customer_branch_biu
      BEFORE INSERT OR UPDATE ON public.parties
      FOR EACH ROW
      EXECUTE FUNCTION public.trg_parties_enforce_customer_branch();
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_parties_customer_requires_branch'
      AND conrelid = 'public.parties'::regclass
  ) THEN
    ALTER TABLE public.parties
      ADD CONSTRAINT chk_parties_customer_requires_branch
      CHECK (deleted_at IS NOT NULL OR type <> 'customer' OR branch_id IS NOT NULL);
  END IF;
END $$;

-- ============================================================================
-- 1C. Tighten fn_canonical_party_currency_balances & fn_canonical_party_balances
-- ============================================================================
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
STABLE SECURITY DEFINER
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
      SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END) AS cur_bal
    FROM public.party_opening_balances ob
    WHERE ob.company_id = p_company_id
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
    ROUND(
      CASE
        WHEN m.cur = v_base_currency THEN m.raw_bal
        WHEN m.raw_bal >= 0 THEN public.fn_to_base_amount(m.cur, m.raw_bal, lr.rate_to_base, v_base_currency)
        ELSE -public.fn_to_base_amount(m.cur, ABS(m.raw_bal), lr.rate_to_base, v_base_currency)
      END,
      4
    )::numeric AS base_balance,
    m.tx_count AS transaction_count,
    m.last_date AS last_activity_date
  FROM public.parties p
  JOIN merged m ON m.pid = p.id
  LEFT JOIN latest_rates lr ON lr.cur = m.cur
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (
      v_target_branch IS NULL
      OR (p.type = 'customer' AND p.branch_id = v_target_branch)
      OR (p.type <> 'customer' AND (p.branch_id = v_target_branch OR p.branch_id IS NULL))
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_canonical_party_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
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
STABLE SECURITY DEFINER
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
    FROM public.fn_canonical_party_currency_balances(p_company_id, v_target_branch)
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
    AND (
      v_target_branch IS NULL
      OR (p.type = 'customer' AND p.branch_id = v_target_branch)
      OR (p.type <> 'customer' AND (p.branch_id = v_target_branch OR p.branch_id IS NULL))
    );
END;
$function$;

-- ============================================================================
-- 1D. Additive Branch-Scoped Party Balance & Currency JSON RPCs
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_party_balances_by_branch_json(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'party_id', b.party_id,
        'balance',  b.net_base_balance,
        'type',     b.party_type
      )
      ORDER BY b.party_id
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b;

  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_party_currencies_by_branch_json(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'party_id', c.party_id,
        'currency_code', c.currency_code,
        'balance', c.currency_balance,
        'transaction_count', c.transaction_count,
        'last_activity_date', c.last_activity_date
      )
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) c;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_party_balances_by_branch_json(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_balances_by_branch_json(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_party_currencies_by_branch_json(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_currencies_by_branch_json(uuid, uuid) TO authenticated, service_role;

-- ============================================================================
-- 1E. Additive Branch-Scoped Statement RPC (get_party_statement_v2) + Credit Analytics
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_party_statement_v2(
  p_company_id uuid,
  p_party_id uuid,
  p_from_date date DEFAULT NULL::date,
  p_to_date date DEFAULT NULL::date,
  p_currency_code text DEFAULT NULL::text,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS json
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_movements json;
  v_party_type text;
  v_party_branch uuid;
  v_target_branch uuid;
  v_base_currency text;
  v_filter_currency text := NULLIF(UPPER(TRIM(COALESCE(p_currency_code, ''))), '');
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT type, branch_id INTO v_party_type, v_party_branch
  FROM public.parties
  WHERE id = p_party_id AND company_id = p_company_id AND deleted_at IS NULL;

  IF v_party_type IS NULL THEN
    RETURN '[]'::json;
  END IF;

  PERFORM public.fn_assert_branch_access(p_company_id, v_party_branch);

  IF v_target_branch IS NOT NULL AND v_party_type = 'customer' AND v_party_branch IS DISTINCT FROM v_target_branch THEN
    RETURN '[]'::json;
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies
  WHERE id = p_company_id;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.entry_date, t.is_bf DESC, t.created_at, t.line_id), '[]'::json)
  INTO v_movements
  FROM (
    SELECT
      sub.line_id, sub.entry_date, sub.created_at, sub.is_bf, sub.ref, sub.operation_type,
      sub.description, sub.type, sub.debit, sub.credit, sub.currency,
      sub.debit_base, sub.credit_base, sub.reference_id, sub.reference_type,
      sub.payment_status, sub.paid_amount, sub.remaining_amount, sub.items_count,
      sub.payment_method,
      SUM(CASE WHEN v_party_type = 'supplier' THEN sub.credit - sub.debit ELSE sub.debit - sub.credit END)
        OVER (PARTITION BY sub.currency ORDER BY sub.entry_date, sub.is_bf DESC, sub.created_at, sub.line_id ROWS UNBOUNDED PRECEDING) AS balance
    FROM (
      SELECT
        'BF-' || ob_prev.currency AS line_id,
        p_from_date AS entry_date,
        (p_from_date::text || ' 00:00:00+00')::timestamptz AS created_at,
        1 AS is_bf,
        'رصيد سابق' AS ref,
        'رصيد ما قبل الفترة' AS operation_type,
        'رصيد مرحل من الفترة السابقة' AS description,
        'brought_forward' AS type,
        ob_prev.debit, ob_prev.credit, ob_prev.currency,
        ob_prev.debit_base, ob_prev.credit_base,
        NULL::uuid AS reference_id,
        'brought_forward' AS reference_type,
        'posted' AS payment_status,
        0::numeric AS paid_amount,
        0::numeric AS remaining_amount,
        0::bigint AS items_count,
        'credit'::text AS payment_method
      FROM (
        SELECT
          prior_raw.currency,
          GREATEST(SUM(prior_raw.debit - prior_raw.credit), 0) AS debit,
          GREATEST(SUM(prior_raw.credit - prior_raw.debit), 0) AS credit,
          GREATEST(SUM(prior_raw.debit_base - prior_raw.credit_base), 0) AS debit_base,
          GREATEST(SUM(prior_raw.credit_base - prior_raw.debit_base), 0) AS credit_base
        FROM (
          SELECT
            UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS currency,
            CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE 0 END AS debit,
            CASE WHEN ob.direction = 'credit' THEN ob.amount ELSE 0 END AS credit,
            CASE WHEN ob.direction = 'debit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS debit_base,
            CASE WHEN ob.direction = 'credit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS credit_base
          FROM public.party_opening_balances ob
          WHERE ob.company_id = p_company_id
            AND ob.party_id = p_party_id
            AND (p_from_date IS NOT NULL AND ob.entry_date < p_from_date)
            AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_filter_currency)
            AND public.fn_is_branch_scoped_row_allowed(ob.company_id, ob.branch_id)
            AND (
              v_target_branch IS NULL
              OR ob.branch_id = v_target_branch
              OR (ob.branch_id IS NULL AND v_party_branch = v_target_branch)
            )

          UNION ALL

          SELECT
            UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS currency,
            CASE
              WHEN jel.debit_amount <= 0 THEN 0::numeric
              WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.debit_amount
              WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
              WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount, jel.exchange_rate)
              ELSE jel.debit_amount
            END AS debit,
            CASE
              WHEN jel.credit_amount <= 0 THEN 0::numeric
              WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.credit_amount
              WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
              WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount, jel.exchange_rate)
              ELSE jel.credit_amount
            END AS credit,
            jel.debit_amount AS debit_base,
            jel.credit_amount AS credit_base
          FROM public.journal_entry_lines jel
          JOIN public.journal_entries je ON je.id = jel.journal_entry_id
          JOIN public.accounts a ON a.id = jel.account_id
          WHERE je.company_id = p_company_id
            AND je.status = 'posted'
            AND je.deleted_at IS NULL
            AND jel.deleted_at IS NULL
            AND jel.party_id = p_party_id
            AND a.deleted_at IS NULL
            AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
            AND (a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%' OR a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%')
            AND (p_from_date IS NOT NULL AND je.entry_date < p_from_date)
            AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_filter_currency)
            AND public.fn_is_branch_scoped_row_allowed(je.company_id, COALESCE(jel.branch_id, je.branch_id))
            AND (
              v_target_branch IS NULL
              OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch
              OR (COALESCE(jel.branch_id, je.branch_id) IS NULL AND v_party_branch = v_target_branch)
            )
        ) prior_raw
        GROUP BY prior_raw.currency
        HAVING SUM(prior_raw.debit - prior_raw.credit) <> 0
      ) ob_prev
      WHERE p_from_date IS NOT NULL

      UNION ALL

      SELECT
        'OB-' || ob.id::text AS line_id,
        ob.entry_date,
        ob.created_at,
        0 AS is_bf,
        'رصيد افتتاحي' AS ref,
        'رصيد افتتاحي' AS operation_type,
        COALESCE(ob.notes, 'رصيد افتتاحي معتمد') AS description,
        'opening_balance' AS type,
        CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE 0 END AS debit,
        CASE WHEN ob.direction = 'credit' THEN ob.amount ELSE 0 END AS credit,
        UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS currency,
        CASE WHEN ob.direction = 'debit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS debit_base,
        CASE WHEN ob.direction = 'credit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS credit_base,
        NULL::uuid AS reference_id,
        'opening_balance' AS reference_type,
        'posted' AS payment_status,
        0::numeric AS paid_amount,
        0::numeric AS remaining_amount,
        0::bigint AS items_count,
        'credit'::text AS payment_method
      FROM public.party_opening_balances ob
      WHERE ob.company_id = p_company_id
        AND ob.party_id = p_party_id
        AND (p_from_date IS NULL OR ob.entry_date >= p_from_date)
        AND (p_to_date IS NULL OR ob.entry_date <= p_to_date)
        AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_filter_currency)
        AND public.fn_is_branch_scoped_row_allowed(ob.company_id, ob.branch_id)
        AND (
          v_target_branch IS NULL
          OR ob.branch_id = v_target_branch
          OR (ob.branch_id IS NULL AND v_party_branch = v_target_branch)
        )

      UNION ALL

      SELECT
        jel.id::text AS line_id,
        je.entry_date,
        jel.created_at,
        0 AS is_bf,
        CASE
          WHEN je.reference_type IN ('sales_invoice', 'invoice') THEN COALESCE(inv.invoice_number, 'INV')
          WHEN je.reference_type = 'purchase_invoice' THEN COALESCE(inv.invoice_number, 'PUR')
          WHEN je.reference_type IN ('payment', 'payment_bond') THEN COALESCE(pay.payment_number, 'PAY')
          WHEN je.reference_type IN ('receipt', 'receipt_bond', 'voucher') THEN COALESCE(pay.payment_number, 'RCV')
          WHEN je.reference_type IN ('sale_return', 'sales_return', 'return_sale') THEN COALESCE(inv.invoice_number, 'RET')
          WHEN je.reference_type IN ('purchase_return', 'return_purchase') THEN COALESCE(inv.invoice_number, 'PRET')
          WHEN je.reference_type = 'expense' THEN 'EXP'
          WHEN je.reference_type = 'settlement' THEN 'SETTLE'
          ELSE COALESCE('JV-' || je.entry_number::text, 'JV')
        END AS ref,
        CASE
          WHEN je.reference_type IN ('sales_invoice', 'invoice') THEN 'فاتورة مبيعات'
          WHEN je.reference_type = 'purchase_invoice' THEN 'فاتورة مشتريات'
          WHEN je.reference_type IN ('payment', 'payment_bond') THEN 'سند صرف'
          WHEN je.reference_type IN ('receipt', 'receipt_bond', 'voucher') THEN 'سند قبض'
          WHEN je.reference_type IN ('sale_return', 'sales_return', 'return_sale') THEN 'مرتجع مبيعات'
          WHEN je.reference_type IN ('purchase_return', 'return_purchase') THEN 'مرتجع مشتريات'
          WHEN je.reference_type = 'expense' THEN 'صرف مصروف'
          WHEN je.reference_type = 'settlement' THEN 'تسوية ومقاصة'
          ELSE 'قيد محاسبي'
        END AS operation_type,
        CASE
          WHEN alloc_meta.allocated_inv_numbers IS NOT NULL THEN
            (CASE WHEN je.reference_type IN ('receipt', 'receipt_bond', 'voucher') THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
            || alloc_meta.allocated_inv_numbers
            || COALESCE(' - سند ' || pay.payment_number, '')
          WHEN pay.notes IS NOT NULL AND TRIM(pay.notes) <> '' THEN
            CASE
              WHEN TRIM(pay.notes) LIKE '%' || COALESCE(pay.payment_number, '') || '%' THEN TRIM(pay.notes)
              ELSE TRIM(pay.notes) || COALESCE(' - سند ' || pay.payment_number, '')
            END
          ELSE COALESCE(jel.description, je.description, 'حركة محاسبية')
        END AS description,
        je.reference_type AS type,
        CASE
          WHEN jel.debit_amount <= 0 THEN 0::numeric
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.debit_amount
          WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
          WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount, jel.exchange_rate)
          ELSE jel.debit_amount
        END AS debit,
        CASE
          WHEN jel.credit_amount <= 0 THEN 0::numeric
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.credit_amount
          WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
          WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount, jel.exchange_rate)
          ELSE jel.credit_amount
        END AS credit,
        UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS currency,
        jel.debit_amount AS debit_base,
        jel.credit_amount AS credit_base,
        COALESCE(inv.id, pay.id, je.reference_id, je.id) AS reference_id,
        COALESCE(je.reference_type, 'journal_entry') AS reference_type,
        CASE
          WHEN inv.id IS NOT NULL THEN
            CASE
              WHEN inv.status = 'paid' OR (COALESCE(inv.paid_amount, 0) >= inv.total_amount - 0.01 AND inv.total_amount > 0) THEN 'paid'
              WHEN COALESCE(inv.paid_amount, 0) > 0.005 THEN 'partial'
              WHEN inv.status IN ('void', 'cancelled') THEN 'void'
              ELSE 'unpaid'
            END
          WHEN pay.id IS NOT NULL THEN
            CASE
              WHEN pay.status = 'posted' THEN 'paid'
              WHEN pay.status = 'void' THEN 'void'
              ELSE 'draft'
            END
          ELSE 'posted'
        END AS payment_status,
        CASE
          WHEN inv.id IS NOT NULL AND UPPER(COALESCE(inv.currency_code, v_base_currency)) <> v_base_currency
               AND COALESCE(inv.total_document_amount, 0) > 0 AND COALESCE(inv.total_amount, 0) > 0
            THEN ROUND((COALESCE(inv.paid_amount, 0) / inv.total_amount) * inv.total_document_amount, 2)
          ELSE COALESCE(inv.paid_amount, pay.amount, 0)::numeric
        END AS paid_amount,
        CASE
          WHEN inv.id IS NOT NULL AND UPPER(COALESCE(inv.currency_code, v_base_currency)) <> v_base_currency
               AND COALESCE(inv.total_document_amount, 0) > 0 AND COALESCE(inv.total_amount, 0) > 0
            THEN GREATEST(
              ROUND(inv.total_document_amount - ROUND((COALESCE(inv.paid_amount, 0) / inv.total_amount) * inv.total_document_amount, 2), 2),
              0
            )
          ELSE COALESCE(GREATEST(inv.total_amount - COALESCE(inv.paid_amount, 0), 0), 0)::numeric
        END AS remaining_amount,
        COALESCE(inv_meta.item_count, 0)::bigint AS items_count,
        COALESCE(inv.payment_method, pay.payment_method, 'credit') AS payment_method
      FROM public.journal_entry_lines jel
      JOIN public.journal_entries je ON je.id = jel.journal_entry_id
      JOIN public.accounts a ON a.id = jel.account_id
      LEFT JOIN public.invoices inv
        ON inv.id = je.reference_id
       AND je.reference_type IN ('sales_invoice', 'invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'return_sale', 'purchase_return', 'return_purchase')
      LEFT JOIN public.payments pay
        ON pay.id = je.reference_id
       AND je.reference_type IN ('payment', 'payment_bond', 'receipt', 'receipt_bond', 'voucher')
      LEFT JOIN LATERAL (
        SELECT string_agg(DISTINCT inv_alloc.invoice_number, ', ') AS allocated_inv_numbers
        FROM public.payment_allocations pa
        JOIN public.invoices inv_alloc ON inv_alloc.id = pa.invoice_id
        WHERE pa.payment_id = pay.id
      ) alloc_meta ON true
      LEFT JOIN LATERAL (SELECT COUNT(*) AS item_count FROM public.invoice_items ii WHERE ii.invoice_id = inv.id) inv_meta ON true
      WHERE je.company_id = p_company_id
        AND je.status = 'posted'
        AND je.deleted_at IS NULL
        AND jel.deleted_at IS NULL
        AND jel.party_id = p_party_id
        AND a.deleted_at IS NULL
        AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
        AND (a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%' OR a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%')
        AND (p_from_date IS NULL OR je.entry_date >= p_from_date)
        AND (p_to_date IS NULL OR je.entry_date <= p_to_date)
        AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_filter_currency)
        AND public.fn_is_branch_scoped_row_allowed(je.company_id, COALESCE(jel.branch_id, je.branch_id))
        AND (
          v_target_branch IS NULL
          OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch
          OR (COALESCE(jel.branch_id, je.branch_id) IS NULL AND v_party_branch = v_target_branch)
        )
    ) sub
  ) t;

  RETURN v_movements;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_party_statement_v2(uuid, uuid, date, date, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_statement_v2(uuid, uuid, date, date, text, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_customer_credit_analytics_v1(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_currency text DEFAULT 'SAR'::text,
  p_period_days integer DEFAULT 90
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_currency text := UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'SAR'));
  v_other_currency text := CASE WHEN UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'SAR')) = 'SAR' THEN 'YER' ELSE 'SAR' END;
  v_period_days integer := GREATEST(7, LEAST(COALESCE(p_period_days, 90), 730));
  v_period_start date := CURRENT_DATE - GREATEST(7, LEAST(COALESCE(p_period_days, 90), 730));
  v_year_start date := CURRENT_DATE - 365;
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  WITH base_parties AS (
    SELECT
      p.id AS party_id,
      p.name,
      p.phone,
      COALESCE(p.status, 'active') AS status,
      p.type AS party_type,
      p.branch_id AS party_branch_id,
      pc.name AS category_name,
      COALESCE(p.credit_limit, 0)::numeric AS credit_limit,
      COALESCE(NULLIF(p.payment_terms_days, 0), 30)::integer AS payment_terms_days,
      COALESCE(p.customer_since, p.created_at::date) AS customer_since
    FROM public.parties p
    LEFT JOIN public.party_categories pc ON pc.id = p.category_id
    WHERE p.company_id = p_company_id
      AND p.deleted_at IS NULL
      AND p.type IN ('customer', 'both')
      AND (
        p_branch_id IS NULL
        OR (p.type = 'customer' AND p.branch_id = p_branch_id)
        OR (p.type = 'both' AND (p.branch_id = p_branch_id OR p.branch_id IS NULL))
      )
  ),
  curr_balances AS (
    SELECT
      cb.party_id,
      SUM(CASE WHEN cb.currency_code = v_currency THEN COALESCE(cb.currency_balance, 0) ELSE 0 END)::numeric AS balance,
      SUM(CASE WHEN cb.currency_code = v_other_currency THEN COALESCE(cb.currency_balance, 0) ELSE 0 END)::numeric AS other_balance
    FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
    GROUP BY cb.party_id
  ),
  party_ledger AS (
    SELECT
      bp.*,
      ROUND(COALESCE(cb.balance, 0), 2) AS balance,
      ROUND(COALESCE(cb.other_balance, 0), 2) AS other_balance
    FROM base_parties bp
    LEFT JOIN curr_balances cb ON cb.party_id = bp.party_id
  ),
  curr_invoices AS (
    SELECT
      i.id,
      i.party_id,
      i.type,
      i.payment_method,
      i.issue_date,
      COALESCE(
        i.due_date,
        (i.issue_date + make_interval(days => pl.payment_terms_days))::date
      ) AS effective_due_date,
      COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0)::numeric AS doc_amount,
      i.created_at,
      pl.balance AS party_balance
    FROM public.invoices i
    JOIN party_ledger pl ON pl.party_id = i.party_id
    WHERE i.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND i.status NOT IN ('void', 'draft')
      AND i.type IN ('sale', 'return_sale')
      AND UPPER(COALESCE(i.currency_code, 'SAR')) = v_currency
      AND (
        p_branch_id IS NULL
        OR i.branch_id = p_branch_id
        OR (i.branch_id IS NULL AND pl.party_branch_id = p_branch_id)
      )
  ),
  fifo_ranked AS (
    SELECT
      ci.party_id,
      ci.issue_date,
      ci.effective_due_date,
      ci.doc_amount,
      ci.party_balance,
      SUM(ci.doc_amount) OVER (
        PARTITION BY ci.party_id
        ORDER BY ci.issue_date DESC, ci.created_at DESC, ci.id DESC
      ) AS cum_doc
    FROM curr_invoices ci
    WHERE ci.type = 'sale'
      AND ci.party_balance > 0.01
      AND ci.doc_amount > 0
  ),
  fifo_slices AS (
    SELECT
      fr.party_id,
      fr.issue_date,
      GREATEST(0, (CURRENT_DATE - fr.effective_due_date))::integer AS days_overdue,
      GREATEST(0, LEAST(fr.doc_amount, fr.party_balance - (fr.cum_doc - fr.doc_amount)))::numeric AS slice_amt
    FROM fifo_ranked fr
    WHERE (fr.cum_doc - fr.doc_amount) < fr.party_balance
  ),
  aging_by_party AS (
    SELECT
      fs.party_id,
      ROUND(SUM(CASE WHEN fs.days_overdue = 0 THEN fs.slice_amt ELSE 0 END), 2) AS b_current,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 1 AND 30 THEN fs.slice_amt ELSE 0 END), 2) AS b_1_30,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 31 AND 60 THEN fs.slice_amt ELSE 0 END), 2) AS b_31_60,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 61 AND 90 THEN fs.slice_amt ELSE 0 END), 2) AS b_61_90,
      ROUND(SUM(CASE WHEN fs.days_overdue > 90 THEN fs.slice_amt ELSE 0 END), 2) AS b_90_plus,
      ROUND(SUM(fs.slice_amt), 2) AS allocated_total,
      MIN(fs.issue_date) AS oldest_unpaid_date,
      MAX(fs.days_overdue) AS max_days_overdue
    FROM fifo_slices fs
    WHERE fs.slice_amt > 0.005
    GROUP BY fs.party_id
  ),
  sales_stats_by_party AS (
    SELECT
      ci.party_id,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS sales_12m,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.payment_method = 'credit' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS credit_sales_12m,
      ROUND(SUM(CASE WHEN ci.type = 'return_sale' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS returns_12m,
      COUNT(*) FILTER (WHERE ci.type = 'sale' AND ci.issue_date >= v_year_start)::integer AS invoices_count_12m,
      MAX(ci.issue_date) FILTER (WHERE ci.type = 'sale') AS last_invoice_date,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.issue_date >= v_period_start THEN ci.doc_amount ELSE 0 END), 2) AS period_total_sales,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.payment_method = 'credit' AND ci.issue_date >= v_period_start THEN ci.doc_amount ELSE 0 END), 2) AS period_credit_sales
    FROM curr_invoices ci
    GROUP BY ci.party_id
  ),
  receipts_by_party AS (
    SELECT
      pm.party_id,
      ROUND(SUM(CASE WHEN pm.payment_date >= v_year_start THEN COALESCE(pm.amount, 0) ELSE 0 END), 2) AS collections_12m,
      ROUND(SUM(CASE WHEN pm.payment_date >= v_period_start THEN COALESCE(pm.amount, 0) ELSE 0 END), 2) AS period_collections,
      MAX(pm.payment_date) AS last_payment_date,
      (ARRAY_AGG(COALESCE(pm.amount, 0) ORDER BY pm.payment_date DESC, pm.created_at DESC))[1]::numeric AS last_payment_amount
    FROM public.payments pm
    JOIN party_ledger pl ON pl.party_id = pm.party_id
    WHERE pm.company_id = p_company_id
      AND pm.deleted_at IS NULL
      AND pm.status NOT IN ('void', 'draft')
      AND pm.type = 'receipt'
      AND UPPER(COALESCE(pm.currency_code, 'SAR')) = v_currency
      AND (
        p_branch_id IS NULL
        OR pm.branch_id = p_branch_id
        OR (pm.branch_id IS NULL AND pl.party_branch_id = p_branch_id)
      )
    GROUP BY pm.party_id
  ),
  promises_by_party AS (
    SELECT DISTINCT ON (ca.customer_id)
      ca.customer_id AS party_id,
      ca.scheduled_at::date AS next_promise_date,
      ca.subject AS next_promise_subject,
      ca.status AS next_promise_status
    FROM public.customer_activities ca
    WHERE ca.company_id = p_company_id
      AND ca.status IN ('pending', 'overdue')
    ORDER BY ca.customer_id, ca.scheduled_at ASC NULLS LAST
  ),
  enriched_customers AS (
    SELECT
      pl.party_id,
      pl.name,
      pl.phone,
      pl.status,
      pl.party_type,
      pl.category_name,
      pl.credit_limit,
      pl.payment_terms_days,
      pl.customer_since,
      pl.balance,
      pl.other_balance AS other_currency_balance,
      v_other_currency AS other_currency_code,
      COALESCE(ag.b_current, 0)::numeric AS aging_current,
      COALESCE(ag.b_1_30, 0)::numeric AS aging_1_30,
      COALESCE(ag.b_31_60, 0)::numeric AS aging_31_60,
      COALESCE(ag.b_61_90, 0)::numeric AS aging_61_90,
      ROUND(
        COALESCE(ag.b_90_plus, 0) +
        CASE
          WHEN pl.balance > 0.01 THEN GREATEST(0, pl.balance - COALESCE(ag.allocated_total, 0))
          ELSE 0
        END,
        2
      ) AS aging_90_plus,
      ag.oldest_unpaid_date,
      CASE
        WHEN pl.balance <= 0.01 THEN 0
        WHEN (pl.balance - COALESCE(ag.allocated_total, 0)) > 0.01 THEN GREATEST(COALESCE(ag.max_days_overdue, 0), 91)
        ELSE COALESCE(ag.max_days_overdue, 0)
      END::integer AS max_days_overdue,
      COALESCE(ss.sales_12m, 0)::numeric AS sales_12m,
      COALESCE(ss.credit_sales_12m, 0)::numeric AS credit_sales_12m,
      COALESCE(ss.returns_12m, 0)::numeric AS returns_12m,
      COALESCE(ss.invoices_count_12m, 0)::integer AS invoices_count_12m,
      ss.last_invoice_date,
      COALESCE(ss.period_total_sales, 0)::numeric AS period_total_sales,
      COALESCE(ss.period_credit_sales, 0)::numeric AS period_credit_sales,
      COALESCE(rp.collections_12m, 0)::numeric AS collections_12m,
      COALESCE(rp.period_collections, 0)::numeric AS period_collections,
      rp.last_payment_date,
      COALESCE(rp.last_payment_amount, 0)::numeric AS last_payment_amount,
      CASE
        WHEN rp.last_payment_date IS NOT NULL THEN GREATEST(0, (CURRENT_DATE - rp.last_payment_date)::integer)
        ELSE NULL
      END AS days_since_last_payment,
      pr.next_promise_date,
      pr.next_promise_subject,
      pr.next_promise_status
    FROM party_ledger pl
    LEFT JOIN aging_by_party ag ON ag.party_id = pl.party_id
    LEFT JOIN sales_stats_by_party ss ON ss.party_id = pl.party_id
    LEFT JOIN receipts_by_party rp ON rp.party_id = pl.party_id
    LEFT JOIN promises_by_party pr ON pr.party_id = pl.party_id
  ),
  top5_debt AS (
    SELECT COALESCE(SUM(ec.balance), 0)::numeric AS top5_sum
    FROM (
      SELECT balance
      FROM enriched_customers
      WHERE balance > 0.01
      ORDER BY balance DESC
      LIMIT 5
    ) ec
  ),
  portfolio_agg AS (
    SELECT
      COUNT(*)::integer AS total_customers,
      COUNT(*) FILTER (WHERE balance > 0.01)::integer AS debtors_count,
      COUNT(*) FILTER (WHERE balance < -0.01)::integer AS creditors_count,
      COUNT(*) FILTER (WHERE ABS(balance) <= 0.01)::integer AS settled_count,
      ROUND(COALESCE(SUM(CASE WHEN balance > 0.01 THEN balance ELSE 0 END), 0), 2) AS total_receivable,
      ROUND(COALESCE(SUM(CASE WHEN balance < -0.01 THEN ABS(balance) ELSE 0 END), 0), 2) AS total_credit_balance,
      ROUND(COALESCE(SUM(aging_current), 0), 2) AS sum_current,
      ROUND(COALESCE(SUM(aging_1_30), 0), 2) AS sum_1_30,
      ROUND(COALESCE(SUM(aging_31_60), 0), 2) AS sum_31_60,
      ROUND(COALESCE(SUM(aging_61_90), 0), 2) AS sum_61_90,
      ROUND(COALESCE(SUM(aging_90_plus), 0), 2) AS sum_90_plus,
      COUNT(*) FILTER (WHERE aging_current > 0.01)::integer AS count_current,
      COUNT(*) FILTER (WHERE aging_1_30 > 0.01)::integer AS count_1_30,
      COUNT(*) FILTER (WHERE aging_31_60 > 0.01)::integer AS count_31_60,
      COUNT(*) FILTER (WHERE aging_61_90 > 0.01)::integer AS count_61_90,
      COUNT(*) FILTER (WHERE aging_90_plus > 0.01)::integer AS count_90_plus,
      ROUND(COALESCE(SUM(period_total_sales), 0), 2) AS period_total_sales,
      ROUND(COALESCE(SUM(period_credit_sales), 0), 2) AS period_credit_sales,
      ROUND(COALESCE(SUM(period_collections), 0), 2) AS period_collections,
      COUNT(*) FILTER (WHERE credit_limit > 0 AND balance > credit_limit)::integer AS over_limit_count,
      ROUND(COALESCE(SUM(CASE WHEN credit_limit > 0 AND balance > credit_limit THEN (balance - credit_limit) ELSE 0 END), 0), 2) AS over_limit_amount
    FROM enriched_customers
  )
  SELECT jsonb_build_object(
    'currency', v_currency,
    'other_currency', v_other_currency,
    'period_days', v_period_days,
    'generated_at', NOW(),
    'summary', (
      SELECT jsonb_build_object(
        'total_customers', pa.total_customers,
        'debtors_count', pa.debtors_count,
        'creditors_count', pa.creditors_count,
        'settled_count', pa.settled_count,
        'total_receivable', pa.total_receivable,
        'total_credit_balance', pa.total_credit_balance,
        'total_overdue', ROUND(pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus, 2),
        'overdue_percent', CASE
          WHEN pa.total_receivable > 0.01
            THEN ROUND(((pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus) / pa.total_receivable) * 100, 1)
          ELSE 0
        END,
        'period_total_sales', pa.period_total_sales,
        'period_credit_sales', pa.period_credit_sales,
        'period_collections', pa.period_collections,
        'dso_days', CASE
          WHEN pa.period_credit_sales > 0.01
            THEN ROUND((pa.total_receivable / pa.period_credit_sales) * v_period_days, 1)
          WHEN pa.period_total_sales > 0.01
            THEN ROUND((pa.total_receivable / pa.period_total_sales) * v_period_days, 1)
          ELSE 0
        END,
        'cei_percent', CASE
          WHEN (pa.period_collections + (pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus)) > 0.01
            THEN ROUND(
              LEAST(
                100,
                (pa.period_collections / (pa.period_collections + (pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus))) * 100
              ),
              1
            )
          ELSE 100
        END,
        'over_limit_count', pa.over_limit_count,
        'over_limit_amount', pa.over_limit_amount,
        'concentration_top5_percent', CASE
          WHEN pa.total_receivable > 0.01
            THEN ROUND((t5.top5_sum / pa.total_receivable) * 100, 1)
          ELSE 0
        END,
        'ecl_provision', ROUND(
          pa.sum_current * 0.005 +
          pa.sum_1_30 * 0.02 +
          pa.sum_31_60 * 0.08 +
          pa.sum_61_90 * 0.25 +
          pa.sum_90_plus * 0.60,
          2
        ),
        'aging', jsonb_build_object(
          'current', pa.sum_current,
          'd1_30', pa.sum_1_30,
          'd31_60', pa.sum_31_60,
          'd61_90', pa.sum_61_90,
          'd90_plus', pa.sum_90_plus,
          'count_current', pa.count_current,
          'count_1_30', pa.count_1_30,
          'count_31_60', pa.count_31_60,
          'count_61_90', pa.count_61_90,
          'count_90_plus', pa.count_90_plus
        )
      )
      FROM portfolio_agg pa
      CROSS JOIN top5_debt t5
    ),
    'customers', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'party_id', ec.party_id,
          'name', ec.name,
          'phone', ec.phone,
          'status', ec.status,
          'party_type', ec.party_type,
          'category_name', ec.category_name,
          'credit_limit', ec.credit_limit,
          'payment_terms_days', ec.payment_terms_days,
          'customer_since', ec.customer_since,
          'balance', ec.balance,
          'other_currency_balance', ec.other_currency_balance,
          'other_currency_code', ec.other_currency_code,
          'aging_current', ec.aging_current,
          'aging_1_30', ec.aging_1_30,
          'aging_31_60', ec.aging_31_60,
          'aging_61_90', ec.aging_61_90,
          'aging_90_plus', ec.aging_90_plus,
          'overdue_amount', ROUND(ec.aging_1_30 + ec.aging_31_60 + ec.aging_61_90 + ec.aging_90_plus, 2),
          'oldest_unpaid_date', ec.oldest_unpaid_date,
          'max_days_overdue', ec.max_days_overdue,
          'sales_12m', ec.sales_12m,
          'credit_sales_12m', ec.credit_sales_12m,
          'returns_12m', ec.returns_12m,
          'invoices_count_12m', ec.invoices_count_12m,
          'last_invoice_date', ec.last_invoice_date,
          'collections_12m', ec.collections_12m,
          'last_payment_date', ec.last_payment_date,
          'last_payment_amount', ec.last_payment_amount,
          'days_since_last_payment', ec.days_since_last_payment,
          'next_promise_date', ec.next_promise_date,
          'next_promise_subject', ec.next_promise_subject,
          'next_promise_status', ec.next_promise_status
        )
        ORDER BY
          CASE WHEN ec.balance > 0.01 THEN 0 ELSE 1 END ASC,
          (ec.aging_90_plus * 3 + ec.aging_61_90 * 2 + ec.aging_31_60 * 1.5 + ec.balance) DESC,
          ec.sales_12m DESC,
          ec.name ASC
      )
      FROM enriched_customers ec
      WHERE ABS(ec.balance) > 0.01
         OR ec.sales_12m > 0.01
         OR ec.credit_limit > 0
         OR ec.next_promise_date IS NOT NULL
    ), '[]'::jsonb)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
