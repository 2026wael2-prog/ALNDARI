-- =============================================================================
-- Wave 51: Canonical Accounting Single Source of Truth & Strict Enforcement
-- =============================================================================
-- Guarantees 0.00 variance across Dashboard, Customers, Reports, Sales, and Debt
-- & Collection by routing all AR/AP balance & receivables metrics through one
-- canonical SQL engine, eliminating duplicate overloads, fixing view/RPC currency
-- & party-type bugs, and enforcing strict cash/journal triggers.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Canonical Per-Currency & Net Party Balance Engine (Single Source of Truth)
-- ---------------------------------------------------------------------------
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
        OR COALESCE(jel.branch_id, je.branch_id) IS NULL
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
      AND (v_target_branch IS NULL OR ob.branch_id = v_target_branch OR ob.branch_id IS NULL)
    GROUP BY
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
  ),
  merged AS (
    SELECT
      COALESCE(j.party_id, o.party_id) AS pid,
      COALESCE(j.cur, o.cur) AS cur,
      COALESCE(j.cur_bal, 0) + COALESCE(o.cur_bal, 0) AS raw_bal,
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
    ROUND(m.raw_bal, 2)::numeric(14,2) AS currency_balance,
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
    AND (v_target_branch IS NULL OR p.branch_id = v_target_branch OR p.branch_id IS NULL);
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
    AND (v_target_branch IS NULL OR p.branch_id = v_target_branch OR p.branch_id IS NULL);
END;
$function$;

-- ---------------------------------------------------------------------------
-- 2. Unify party_balances_by_currency & party_balances Views (security_invoker)
-- ---------------------------------------------------------------------------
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
    )::numeric(14,2) AS balance,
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
    SUM(CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END)::numeric(14,2) AS balance,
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
  SUM(balance)::numeric(14,2) AS balance,
  SUM(transaction_count)::integer AS transaction_count,
  MAX(last_activity_date) AS last_activity_date
FROM combined
GROUP BY party_id, company_id, currency_code;

CREATE OR REPLACE VIEW public.party_balances
WITH (security_invoker = true)
AS
WITH company_base AS (
  SELECT c.id AS company_id,
         UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')) AS base_currency
  FROM public.companies c
),
latest_rates AS (
  SELECT DISTINCT ON (er.company_id, UPPER(TRIM(er.currency_code)))
    er.company_id,
    UPPER(TRIM(er.currency_code)) AS currency_code,
    er.rate_to_base
  FROM public.exchange_rates er
  WHERE er.effective_date <= CURRENT_DATE
  ORDER BY er.company_id, UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
),
valued AS (
  SELECT
    pbc.party_id,
    pbc.company_id,
    ROUND(SUM(
      CASE
        WHEN UPPER(TRIM(pbc.currency_code)) = COALESCE(cb.base_currency, 'SAR') THEN pbc.balance
        WHEN pbc.balance >= 0 THEN
          public.fn_to_base_amount(pbc.currency_code, pbc.balance, lr.rate_to_base, COALESCE(cb.base_currency, 'SAR'))
        ELSE
          -public.fn_to_base_amount(pbc.currency_code, ABS(pbc.balance), lr.rate_to_base, COALESCE(cb.base_currency, 'SAR'))
      END
    ), 2)::numeric(14,2) AS balance
  FROM public.party_balances_by_currency pbc
  LEFT JOIN company_base cb ON cb.company_id = pbc.company_id
  LEFT JOIN latest_rates lr
    ON lr.company_id = pbc.company_id
   AND lr.currency_code = UPPER(TRIM(pbc.currency_code))
  GROUP BY pbc.party_id, pbc.company_id
)
SELECT
  p.id AS party_id,
  p.company_id,
  p.type::text AS type,
  COALESCE(v.balance, 0.00)::numeric(14,2) AS balance
FROM public.parties p
LEFT JOIN valued v ON v.party_id = p.id AND v.company_id = p.company_id
WHERE p.deleted_at IS NULL;

REVOKE ALL ON public.party_balances, public.party_balances_by_currency FROM PUBLIC, anon;
GRANT SELECT ON public.party_balances, public.party_balances_by_currency TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 3. Drop Ambiguous Overload & Unify ALL Reporting / Dashboard / Sales / Debt RPCs
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.report_debts(uuid);

CREATE OR REPLACE FUNCTION public.get_party_currencies_by_company(p_company_id uuid)
RETURNS TABLE(
  party_id uuid,
  currency_code text,
  balance numeric,
  transaction_count integer,
  last_activity_date date
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT
    c.party_id,
    c.currency_code,
    c.currency_balance AS balance,
    c.transaction_count,
    c.last_activity_date
  FROM public.fn_canonical_party_currency_balances(p_company_id, NULL) c;
$function$;

CREATE OR REPLACE FUNCTION public.get_party_balances_by_company(p_company_id uuid)
RETURNS TABLE(party_id uuid, balance numeric, type text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT
    b.party_id,
    b.net_base_balance AS balance,
    b.party_type AS type
  FROM public.fn_canonical_party_balances(p_company_id, NULL) b;
$function$;

CREATE OR REPLACE FUNCTION public.get_dashboard_summary(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    vc uuid;
    v_target_branch uuid;
    v_total_debts NUMERIC := 0;
    v_total_supplier_debts NUMERIC := 0;
    v_total_cogs NUMERIC := 0;
    v_res jsonb;
BEGIN
    vc := public.verify_company_access(p_company_id);
    v_target_branch := public.fn_resolve_authorized_branch(vc, p_branch_id);

    SELECT
      COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('customer', 'both') AND b.net_base_balance > 0 THEN b.net_base_balance ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('supplier', 'both') AND b.net_base_balance < 0 THEN ABS(b.net_base_balance) ELSE 0 END), 2), 0)
    INTO v_total_debts, v_total_supplier_debts
    FROM public.fn_canonical_party_balances(vc, v_target_branch) b;

    SELECT COALESCE(ROUND(SUM(
      CASE
        WHEN i.type = 'sale' THEN
          public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
        WHEN i.type IN ('sale_return', 'return_sale') THEN
          -public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
        ELSE 0
      END
    ), 2), 0) INTO v_total_cogs
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.products p ON p.id = ii.product_id
    WHERE i.company_id = vc AND i.deleted_at IS NULL
      AND i.status IN ('posted','paid','confirmed','partially_paid')
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND (p_date_from IS NULL OR i.issue_date >= p_date_from)
      AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
      AND (v_target_branch IS NULL OR i.branch_id = v_target_branch);

    WITH inv_summary AS (
      SELECT
        COALESCE(ROUND(SUM(CASE
          WHEN i.type = 'sale' AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          WHEN i.type IN ('sale_return', 'return_sale') AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            -1 * public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          ELSE 0 END), 2), 0) AS total_sales,
        COALESCE(ROUND(SUM(CASE
          WHEN i.type = 'purchase' AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          WHEN i.type IN ('purchase_return', 'return_purchase') AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            -1 * public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          ELSE 0 END), 2), 0) AS total_purchases,
        COUNT(*) FILTER (
          WHERE i.type = 'sale' AND i.status NOT IN ('draft', 'void')
            AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
        ) AS invoice_count
      FROM public.invoices i
      WHERE i.company_id = vc AND i.deleted_at IS NULL
        AND (v_target_branch IS NULL OR i.branch_id = v_target_branch)
    ),
    pay_summary AS (
      SELECT
        COALESCE(ROUND(SUM(CASE WHEN p.type = 'receipt' AND (p_date_from IS NULL OR p.payment_date >= p_date_from) AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
          THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0) AS receipt_bonds,
        COALESCE(ROUND(SUM(CASE WHEN p.type IN ('disbursement', 'payment') AND (p_date_from IS NULL OR p.payment_date >= p_date_from) AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
          THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0) AS payment_bonds
      FROM public.payments p
      WHERE p.company_id = vc AND p.status = 'posted' AND p.deleted_at IS NULL
        AND (v_target_branch IS NULL OR p.branch_id = v_target_branch)
    ),
    exp_summary AS (
      SELECT
        COALESCE(ROUND(SUM(CASE
          WHEN (
            (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
            OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
          )
          AND a.code <> 'MZ-121556'
          THEN jel.debit_amount - jel.credit_amount
          ELSE 0 END), 2), 0) AS total_expenses
      FROM public.journal_entry_lines jel
      JOIN public.accounts a ON a.id = jel.account_id
      JOIN public.journal_entries je ON je.id = jel.journal_entry_id
      WHERE a.company_id = vc AND a.deleted_at IS NULL AND jel.deleted_at IS NULL AND je.deleted_at IS NULL AND je.status = 'posted'
        AND COALESCE(je.reference_type, '') NOT IN ('opening', 'opening_balance', 'closing', 'closing_entry', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
        AND (p_date_from IS NULL OR je.entry_date >= p_date_from) AND (p_date_to IS NULL OR je.entry_date <= p_date_to)
        AND (v_target_branch IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch)
    )
    SELECT jsonb_build_object(
      'total_sales', inv.total_sales,
      'total_purchases', inv.total_purchases,
      'total_expenses', exp.total_expenses,
      'total_cogs', v_total_cogs,
      'gross_profit', ROUND(inv.total_sales - v_total_cogs, 2),
      'receipt_bonds', pay.receipt_bonds,
      'payment_bonds', pay.payment_bonds,
      'total_debts', v_total_debts,
      'total_supplier_debts', v_total_supplier_debts,
      'invoice_count', inv.invoice_count
    ) INTO v_res
    FROM inv_summary inv CROSS JOIN pay_summary pay CROSS JOIN exp_summary exp;

    RETURN v_res;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_dashboard_totals(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_sales          numeric;
  v_purchases      numeric;
  v_expenses       numeric;
  v_debts          numeric;
  v_supplier_debts numeric;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT COALESCE(SUM(
    CASE
      WHEN i.type = 'sale' THEN i.total_amount
      WHEN i.type IN ('sale_return', 'return_sale') THEN -i.total_amount
      ELSE 0
    END
  ), 0)
  INTO v_sales
  FROM public.invoices i
  WHERE i.company_id = p_company_id
    AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    AND i.type IN ('sale', 'sale_return', 'return_sale')
    AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
    AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
    AND i.deleted_at IS NULL;

  SELECT COALESCE(SUM(
    CASE
      WHEN i.type = 'purchase' THEN i.total_amount
      WHEN i.type IN ('purchase_return', 'return_purchase') THEN -i.total_amount
      ELSE 0
    END
  ), 0)
  INTO v_purchases
  FROM public.invoices i
  WHERE i.company_id = p_company_id
    AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    AND i.type IN ('purchase', 'purchase_return', 'return_purchase')
    AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
    AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
    AND i.deleted_at IS NULL;

  SELECT COALESCE(SUM(
    public.fn_to_base_amount(e.currency_code, e.amount, e.exchange_rate)
  ), 0)
  INTO v_expenses
  FROM public.expenses e
  WHERE e.company_id = p_company_id
    AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
    AND e.status IN ('posted', 'paid')
    AND e.deleted_at IS NULL;

  SELECT
    COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('customer', 'both') AND b.net_base_balance > 0 THEN b.net_base_balance ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('supplier', 'both') AND b.net_base_balance < 0 THEN ABS(b.net_base_balance) ELSE 0 END), 2), 0)
  INTO v_debts, v_supplier_debts
  FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b;

  RETURN json_build_object(
    'total_sales',          ROUND(v_sales,          2),
    'total_purchases',      ROUND(v_purchases,      2),
    'total_expenses',       ROUND(v_expenses,       2),
    'total_debts',          ROUND(v_debts,          2),
    'total_supplier_debts', ROUND(v_supplier_debts, 2)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_customer_stats(p_company_id uuid)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  result json;
  v_branch_id uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, NULL);

  SELECT json_build_object(
    'totalCustomers', COUNT(*),
    'activeCustomers', COUNT(*) FILTER (WHERE p.status = 'active'),
    'newThisMonth', COUNT(*) FILTER (WHERE p.customer_since >= DATE_TRUNC('month', CURRENT_DATE)),
    'avgInvoicesPerCustomer', COALESCE(AVG(p.total_invoices_count), 0),
    'totalOutstanding', COALESCE(ROUND(SUM(CASE WHEN cpb.net_base_balance > 0 THEN cpb.net_base_balance ELSE 0 END), 2), 0),
    'highValueCustomers', COUNT(*) FILTER (WHERE p.total_paid_amount > 10000)
  ) INTO result
  FROM public.parties p
  LEFT JOIN public.fn_canonical_party_balances(p_company_id, v_branch_id) cpb
    ON cpb.party_id = p.id
  WHERE p.company_id = p_company_id
    AND p.type IN ('customer', 'both')
    AND p.deleted_at IS NULL
    AND (v_branch_id IS NULL OR p.branch_id = v_branch_id OR p.branch_id IS NULL);

  RETURN result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.report_debts(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_receivables numeric := 0;
  v_payables numeric := 0;
  v_debts json;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  WITH canonical AS (
    SELECT
      b.party_id AS id,
      p.name,
      p.phone,
      b.party_type AS type,
      ROUND(b.net_base_balance, 2) AS remaining_amount
    FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b
    JOIN public.parties p ON p.id = b.party_id
  ),
  active_debts AS (
    SELECT id, name, phone, type, remaining_amount
    FROM canonical
    WHERE ABS(remaining_amount) > 0.01
    ORDER BY ABS(remaining_amount) DESC
  )
  SELECT
    COALESCE((SELECT ROUND(SUM(c.remaining_amount), 2) FROM canonical c WHERE c.remaining_amount > 0 AND c.type IN ('customer', 'both')), 0),
    COALESCE((SELECT ROUND(SUM(ABS(c.remaining_amount)), 2) FROM canonical c WHERE c.remaining_amount < 0 AND c.type IN ('supplier', 'both')), 0),
    COALESCE((SELECT json_agg(row_to_json(ad)) FROM active_debts ad), '[]'::json)
  INTO v_receivables, v_payables, v_debts;

  RETURN json_build_object(
    'summary', json_build_object(
      'receivables', ROUND(v_receivables, 2),
      'payables', ROUND(v_payables, 2)
    ),
    'debts', v_debts
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_sales_stats_summary(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  vc uuid;
  v_auth_branches uuid[];
  v_target_branch uuid;
  v_claims text := current_setting('request.jwt.claims', true);
  v_is_privileged boolean;
  v_invoice_count bigint := 0;
  v_return_count bigint := 0;
  v_gross_sales numeric := 0;
  v_total_returns numeric := 0;
  v_total_discount numeric := 0;
  v_net_sales numeric := 0;
  v_cash_sales numeric := 0;
  v_credit_sales numeric := 0;
  v_credit_returns numeric := 0;
  v_credit_inline_paid numeric := 0;
  v_payments_receipts numeric := 0;
  v_gl_ar_credits_extra numeric := 0;
  v_receipt_bonds_collected numeric := 0;
  v_total_collected numeric := 0;
  v_total_remaining_credit numeric := 0;
  v_avg_sale numeric := 0;
  v_last_30_sales numeric := 0;
  v_prev_30_sales numeric := 0;
  v_monthly_growth numeric := NULL;
  v_today date := CURRENT_DATE;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  vc := public.verify_company_access(p_company_id);

  v_is_privileged := public.is_super_admin()
    OR (v_claims IS NOT NULL AND btrim(v_claims) <> '' AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
    OR ((v_claims IS NULL OR btrim(v_claims) = '') AND session_user IN ('postgres', 'supabase_admin'));

  SELECT array_agg(b) INTO v_auth_branches
  FROM public.get_auth_branches(vc) b;

  IF v_auth_branches IS NULL OR array_length(v_auth_branches, 1) = 0 THEN
    IF v_is_privileged THEN
      SELECT array_agg(id) INTO v_auth_branches FROM public.branches WHERE company_id = vc;
    END IF;
  END IF;

  IF v_auth_branches IS NULL OR array_length(v_auth_branches, 1) = 0 THEN
    RETURN jsonb_build_object(
      'invoice_count', 0, 'return_count', 0,
      'gross_sales', 0, 'total_returns', 0, 'total_discount', 0,
      'net_sales', 0, 'cash_sales', 0, 'credit_sales', 0,
      'receipt_bonds_collected', 0, 'total_collected', 0,
      'total_remaining_credit', 0, 'avg_sale', 0, 'monthly_growth', NULL
    );
  END IF;

  IF p_branch_id IS NOT NULL THEN
    IF NOT (p_branch_id = ANY(v_auth_branches)) AND NOT v_is_privileged THEN
      RAISE EXCEPTION 'غير مصرح بالوصول إلى بيانات هذا الفرع' USING ERRCODE = '42501';
    END IF;
    v_target_branch := p_branch_id;
  END IF;

  WITH inv_norm AS (
    SELECT
      i.type,
      i.issue_date,
      COALESCE(LOWER(TRIM(i.payment_method)), 'cash') AS method,
      CASE
        WHEN i.total_amount IS NULL OR i.total_amount = 0 THEN 0::numeric
        WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(i.total_amount, 4)
        WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount, 4)
        WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(i.total_amount, 4)
        WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount * i.exchange_rate, 4)
        WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(i.total_amount / i.exchange_rate, 4)
        ELSE ROUND(i.total_amount * i.exchange_rate, 4)
      END AS base_amt,
      CASE
        WHEN COALESCE(i.paid_amount, 0) <= 0 OR COALESCE(i.total_amount, 0) <= 0 THEN 0::numeric
        WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(LEAST(i.total_amount, i.paid_amount), 4)
        WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(LEAST(i.total_amount, i.paid_amount), 4)
        WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(LEAST(i.total_amount, i.paid_amount), 4)
        WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(LEAST(i.total_amount, i.paid_amount) * i.exchange_rate, 4)
        WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(LEAST(i.total_amount, i.paid_amount) / i.exchange_rate, 4)
        ELSE ROUND(LEAST(i.total_amount, i.paid_amount) * i.exchange_rate, 4)
      END AS base_paid,
      CASE
        WHEN i.discount_amount IS NULL OR i.discount_amount = 0 THEN 0::numeric
        WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(i.discount_amount, 4)
        WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.discount_amount, 4)
        WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(i.discount_amount, 4)
        WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.discount_amount * i.exchange_rate, 4)
        WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(i.discount_amount / i.exchange_rate, 4)
        ELSE ROUND(i.discount_amount * i.exchange_rate, 4)
      END AS base_disc
    FROM public.invoices i
    WHERE i.company_id = vc
      AND i.deleted_at IS NULL
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND (
        (v_target_branch IS NOT NULL AND i.branch_id = v_target_branch)
        OR (v_target_branch IS NULL AND (i.branch_id = ANY(v_auth_branches) OR i.branch_id IS NULL))
      )
      AND (p_date_from IS NULL OR i.issue_date >= p_date_from)
      AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
  )
  SELECT
    COUNT(*) FILTER (WHERE type = 'sale'),
    COUNT(*) FILTER (WHERE type IN ('sale_return', 'return_sale')),
    COALESCE(ROUND(SUM(base_amt) FILTER (WHERE type = 'sale'), 2), 0),
    COALESCE(ROUND(SUM(base_amt) FILTER (WHERE type IN ('sale_return', 'return_sale')), 2), 0),
    COALESCE(ROUND(SUM(base_disc) FILTER (WHERE type = 'sale'), 2), 0),
    COALESCE(ROUND(SUM(base_amt) FILTER (WHERE type = 'sale' AND method = 'cash'), 2), 0)
      - COALESCE(ROUND(SUM(base_amt) FILTER (WHERE type IN ('sale_return', 'return_sale') AND method = 'cash'), 2), 0),
    COALESCE(ROUND(SUM(base_amt) FILTER (WHERE type = 'sale' AND method <> 'cash'), 2), 0),
    COALESCE(ROUND(SUM(base_amt) FILTER (WHERE type IN ('sale_return', 'return_sale') AND method <> 'cash'), 2), 0),
    COALESCE(ROUND(SUM(base_paid) FILTER (WHERE type = 'sale' AND method <> 'cash'), 2), 0),
    COALESCE(SUM(CASE
      WHEN issue_date >= (v_today - 30) AND type = 'sale' THEN base_amt
      WHEN issue_date >= (v_today - 30) AND type IN ('sale_return', 'return_sale') THEN -base_amt
      ELSE 0
    END), 0),
    COALESCE(SUM(CASE
      WHEN issue_date >= (v_today - 60) AND issue_date < (v_today - 30) AND type = 'sale' THEN base_amt
      WHEN issue_date >= (v_today - 60) AND issue_date < (v_today - 30) AND type IN ('sale_return', 'return_sale') THEN -base_amt
      ELSE 0
    END), 0)
  INTO
    v_invoice_count,
    v_return_count,
    v_gross_sales,
    v_total_returns,
    v_total_discount,
    v_cash_sales,
    v_credit_sales,
    v_credit_returns,
    v_credit_inline_paid,
    v_last_30_sales,
    v_prev_30_sales
  FROM inv_norm;

  v_net_sales := ROUND(v_gross_sales - v_total_returns, 2);
  v_avg_sale := CASE WHEN v_invoice_count > 0 THEN ROUND(v_net_sales / v_invoice_count, 2) ELSE 0 END;

  IF p_date_from IS NOT NULL OR p_date_to IS NOT NULL THEN
    SELECT
      COALESCE(SUM(CASE
        WHEN i.issue_date >= (v_today - 30) AND i.type = 'sale' THEN
          CASE
            WHEN i.total_amount IS NULL OR i.total_amount = 0 THEN 0::numeric
            WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(i.total_amount, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount * i.exchange_rate, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(i.total_amount / i.exchange_rate, 4)
            ELSE ROUND(i.total_amount * i.exchange_rate, 4)
          END
        WHEN i.issue_date >= (v_today - 30) AND i.type IN ('sale_return', 'return_sale') THEN
          -CASE
            WHEN i.total_amount IS NULL OR i.total_amount = 0 THEN 0::numeric
            WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(i.total_amount, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount * i.exchange_rate, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(i.total_amount / i.exchange_rate, 4)
            ELSE ROUND(i.total_amount * i.exchange_rate, 4)
          END
        ELSE 0
      END), 0),
      COALESCE(SUM(CASE
        WHEN i.issue_date >= (v_today - 60) AND i.issue_date < (v_today - 30) AND i.type = 'sale' THEN
          CASE
            WHEN i.total_amount IS NULL OR i.total_amount = 0 THEN 0::numeric
            WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(i.total_amount, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount * i.exchange_rate, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(i.total_amount / i.exchange_rate, 4)
            ELSE ROUND(i.total_amount * i.exchange_rate, 4)
          END
        WHEN i.issue_date >= (v_today - 60) AND i.issue_date < (v_today - 30) AND i.type IN ('sale_return', 'return_sale') THEN
          -CASE
            WHEN i.total_amount IS NULL OR i.total_amount = 0 THEN 0::numeric
            WHEN UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) = 'SAR' THEN ROUND(i.total_amount, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' AND COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) <= 0 THEN ROUND(i.total_amount, 4)
            WHEN COALESCE(i.exchange_rate, 1) < 1 THEN ROUND(i.total_amount * i.exchange_rate, 4)
            WHEN UPPER(TRIM(i.currency_code)) = 'YER' THEN ROUND(i.total_amount / i.exchange_rate, 4)
            ELSE ROUND(i.total_amount * i.exchange_rate, 4)
          END
        ELSE 0
      END), 0)
    INTO v_last_30_sales, v_prev_30_sales
    FROM public.invoices i
    WHERE i.company_id = vc
      AND i.deleted_at IS NULL
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.issue_date >= (v_today - 60)
      AND (
        (v_target_branch IS NOT NULL AND i.branch_id = v_target_branch)
        OR (v_target_branch IS NULL AND (i.branch_id = ANY(v_auth_branches) OR i.branch_id IS NULL))
      );
  END IF;

  SELECT COALESCE(ROUND(SUM(
    CASE
      WHEN p.amount IS NULL OR p.amount = 0 THEN 0::numeric
      WHEN UPPER(TRIM(COALESCE(p.currency_code, 'SAR'))) = 'SAR' THEN ROUND(p.amount, 4)
      WHEN COALESCE(p.exchange_rate, 1) <= 0 THEN ROUND(p.amount, 4)
      WHEN COALESCE(p.exchange_rate, 1) < 1 THEN ROUND(p.amount * p.exchange_rate, 4)
      WHEN UPPER(TRIM(p.currency_code)) = 'YER' THEN ROUND(p.amount / p.exchange_rate, 4)
      ELSE ROUND(p.amount * p.exchange_rate, 4)
    END
  ), 2), 0)
  INTO v_payments_receipts
  FROM public.payments p
  JOIN public.parties pt ON pt.id = p.party_id
  WHERE p.company_id = vc
    AND p.deleted_at IS NULL
    AND p.status = 'posted'
    AND p.type = 'receipt'
    AND pt.deleted_at IS NULL
    AND pt.type IN ('customer', 'both')
    AND pt.name NOT ILIKE '%صندوق الفايض%'
    AND pt.name NOT ILIKE '%معالجة فوارق%'
    AND (
      (v_target_branch IS NOT NULL AND p.branch_id = v_target_branch)
      OR (v_target_branch IS NULL AND (p.branch_id = ANY(v_auth_branches) OR p.branch_id IS NULL))
    )
    AND (p_date_from IS NULL OR p.payment_date >= p_date_from)
    AND (p_date_to IS NULL OR p.payment_date <= p_date_to);

  SELECT COALESCE(ROUND(SUM(jel.credit_amount), 2), 0)
  INTO v_gl_ar_credits_extra
  FROM public.journal_entries je
  JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
  JOIN public.accounts a ON a.id = jel.account_id
  WHERE je.company_id = vc
    AND jel.company_id = vc
    AND a.company_id = vc
    AND a.deleted_at IS NULL
    AND (a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%')
    AND a.name_ar NOT ILIKE '%صندوق الفايض%'
    AND a.name_ar NOT ILIKE '%معالجة فوارق%'
    AND jel.deleted_at IS NULL
    AND je.deleted_at IS NULL
    AND je.status = 'posted'
    AND je.reference_type IN ('voucher', 'other', 'manual', 'settlement', 'receipt_bond')
    AND NOT EXISTS (
      SELECT 1 FROM public.payments p2
      WHERE p2.id = je.reference_id AND p2.deleted_at IS NULL
    )
    AND (
      (v_target_branch IS NOT NULL AND (jel.branch_id = v_target_branch OR je.branch_id = v_target_branch))
      OR (v_target_branch IS NULL AND (jel.branch_id = ANY(v_auth_branches) OR jel.branch_id IS NULL))
    )
    AND (p_date_from IS NULL OR je.entry_date >= p_date_from)
    AND (p_date_to IS NULL OR je.entry_date <= p_date_to);

  v_receipt_bonds_collected := ROUND(v_payments_receipts + v_gl_ar_credits_extra, 2);
  v_total_collected := ROUND(GREATEST(0, v_cash_sales) + v_credit_inline_paid + v_receipt_bonds_collected, 2);

  IF p_date_from IS NULL AND p_date_to IS NULL THEN
    SELECT COALESCE(ROUND(SUM(b.net_base_balance), 2), 0)
    INTO v_total_remaining_credit
    FROM public.fn_canonical_party_balances(vc, v_target_branch) b
    WHERE b.party_type IN ('customer', 'both')
      AND b.net_base_balance > 0;
  ELSE
    v_total_remaining_credit := GREATEST(0, ROUND(v_credit_sales - v_credit_returns - v_credit_inline_paid - v_receipt_bonds_collected, 2));
  END IF;

  IF v_prev_30_sales > 0 THEN
    v_monthly_growth := ROUND(((v_last_30_sales - v_prev_30_sales) / v_prev_30_sales) * 100, 2);
  END IF;

  RETURN jsonb_build_object(
    'invoice_count', v_invoice_count,
    'return_count', v_return_count,
    'gross_sales', v_gross_sales,
    'total_returns', v_total_returns,
    'total_discount', v_total_discount,
    'net_sales', v_net_sales,
    'cash_sales', GREATEST(0, v_cash_sales),
    'credit_sales', v_credit_sales,
    'receipt_bonds_collected', v_receipt_bonds_collected,
    'total_collected', v_total_collected,
    'total_remaining_credit', v_total_remaining_credit,
    'avg_sale', v_avg_sale,
    'monthly_growth', v_monthly_growth
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- 4. Fix Debt & Collection RPCs (No Supplier Leak, Per-Currency Aging, Base-Currency Sort)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_debt_followup_dashboard(
  p_company_id uuid,
  p_due_soon_days integer DEFAULT 7,
  p_critical_days integer DEFAULT 30,
  p_reminder_window_days integer DEFAULT 3,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_limit integer DEFAULT NULL::integer
)
RETURNS TABLE(
  party_id uuid,
  party_name text,
  party_phone text,
  category text,
  credit_limit numeric,
  currency_code text,
  outstanding_balance numeric,
  overdue_amount numeric,
  oldest_due_date date,
  next_due_date date,
  days_overdue integer,
  classification text,
  reminder_status text,
  last_reminded_at timestamp with time zone,
  last_contact_date timestamp with time zone,
  has_broken_promise boolean,
  pending_promise_count bigint,
  pending_promise_amount numeric,
  pending_promise_date date,
  invoice_count bigint,
  opening_balance numeric,
  escalation_stage text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_today DATE := CURRENT_DATE;
    v_allowed_branches uuid[];
    v_target_branches uuid[];
    v_claims text := current_setting('request.jwt.claims', true);
    v_is_super boolean;
    v_has_all_branches boolean := false;
    v_stage_call integer;
    v_stage_visit integer;
    v_stage_legal integer;
    v_effective_limit integer;
    v_base_currency text := 'SAR';
BEGIN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    PERFORM public.fn_assert_company_access(p_company_id);

    v_effective_limit := COALESCE(p_limit, 100);

    SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
      INTO v_base_currency
      FROM public.companies c
     WHERE c.id = p_company_id
     LIMIT 1;
    v_base_currency := COALESCE(v_base_currency, 'SAR');

    SELECT c.stage_call_days, c.stage_visit_days, c.stage_legal_days
      INTO v_stage_call, v_stage_visit, v_stage_legal
      FROM public.debt_followup_config c
     WHERE c.company_id = p_company_id
     LIMIT 1;

    v_stage_call  := COALESCE(v_stage_call, 30);
    v_stage_visit := COALESCE(v_stage_visit, 60);
    v_stage_legal := COALESCE(v_stage_legal, 90);

    v_is_super := public.is_super_admin()
      OR (v_claims IS NOT NULL AND btrim(v_claims) <> '' AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
      OR ((v_claims IS NULL OR btrim(v_claims) = '') AND session_user IN ('postgres', 'supabase_admin'));

    SELECT ARRAY_AGG(b) INTO v_allowed_branches FROM public.get_auth_branches(p_company_id) AS b;

    IF v_allowed_branches IS NULL OR ARRAY_LENGTH(v_allowed_branches, 1) = 0 THEN
        IF v_is_super THEN
            SELECT ARRAY_AGG(id) INTO v_allowed_branches FROM public.branches WHERE company_id = p_company_id;
        ELSE
            RETURN;
        END IF;
    END IF;

    IF p_branch_id IS NOT NULL THEN
        IF NOT (p_branch_id = ANY(v_allowed_branches)) AND NOT v_is_super THEN
            RETURN;
        END IF;
        v_target_branches := ARRAY[p_branch_id];
    ELSE
        v_target_branches := v_allowed_branches;
        SELECT (COUNT(*) = (SELECT COUNT(*) FROM public.branches WHERE company_id = p_company_id))
        INTO v_has_all_branches
        FROM unnest(v_allowed_branches);
    END IF;

    RETURN QUERY
    WITH latest_rates AS (
        SELECT DISTINCT ON (UPPER(TRIM(er.currency_code)))
               UPPER(TRIM(er.currency_code)) AS cur,
               er.rate_to_base
          FROM public.exchange_rates er
         WHERE er.company_id = p_company_id
           AND er.effective_date <= v_today
         ORDER BY UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
    ),
    canonical_cur AS (
        SELECT *
          FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
         WHERE cb.party_type IN ('customer', 'both')
           AND cb.is_collectible = true
           AND cb.currency_balance > 0
    ),
    invoice_aging AS (
        SELECT i.party_id,
               UPPER(COALESCE(NULLIF(TRIM(i.currency_code), ''), v_base_currency)) AS cur,
               -- invoices.total_amount and paid_amount are stored in base currency (SAR)
               SUM(CASE WHEN i.due_date < v_today
                        THEN GREATEST(0, i.total_amount - COALESCE(i.paid_amount, 0)) ELSE 0 END) AS overdue_base_amount,
               MIN(i.due_date) FILTER (WHERE i.due_date < v_today) AS oldest_due_date,
               MIN(i.due_date) FILTER (WHERE i.due_date >= v_today) AS next_due_date,
               COUNT(*) AS invoice_count
          FROM public.invoices i
         WHERE i.company_id = p_company_id
           AND i.type = 'sale'
           AND COALESCE(LOWER(TRIM(i.payment_method)), 'credit') <> 'cash'
           AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
           AND i.status IN ('posted', 'confirmed', 'partially_paid')
           AND (i.total_amount - COALESCE(i.paid_amount, 0)) > 0
           AND i.deleted_at IS NULL
           AND i.party_id IS NOT NULL
           AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
           AND (p_branch_id IS NOT NULL OR v_is_super OR v_has_all_branches OR i.branch_id = ANY(v_target_branches))
         GROUP BY i.party_id, UPPER(COALESCE(NULLIF(TRIM(i.currency_code), ''), v_base_currency))
    ),
    opening_balances AS (
        SELECT ob.party_id,
               UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
               SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END) AS opening_amount
          FROM public.party_opening_balances ob
         WHERE ob.company_id = p_company_id
           AND (p_branch_id IS NULL OR ob.branch_id = p_branch_id)
           AND (p_branch_id IS NOT NULL OR v_is_super OR v_has_all_branches OR ob.branch_id = ANY(v_target_branches))
         GROUP BY ob.party_id, UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
    ),
    ranked_candidates AS (
        SELECT cb.party_id,
               p.name::TEXT AS party_name,
               p.phone::TEXT AS party_phone,
               COALESCE(pc.name, '---')::TEXT AS category,
               p.credit_limit,
               cb.currency_code,
               cb.currency_balance AS outstanding_balance,
               cb.base_balance AS sort_base_balance,
               CASE
                 WHEN COALESCE(ag.overdue_base_amount, 0) <= 0 THEN 0::numeric
                 WHEN cb.currency_code = v_base_currency THEN ROUND(ag.overdue_base_amount, 2)
                 WHEN COALESCE(lr.rate_to_base, 0) > 0 THEN ROUND(public.fn_from_base_amount(cb.currency_code, ag.overdue_base_amount, lr.rate_to_base), 2)
                 ELSE ROUND(ag.overdue_base_amount, 2)
               END AS overdue_amount,
               ag.oldest_due_date,
               ag.next_due_date,
               CASE WHEN ag.oldest_due_date IS NOT NULL THEN (v_today - ag.oldest_due_date) ELSE 0 END AS days_overdue,
               CASE
                   WHEN ag.oldest_due_date IS NOT NULL AND (v_today - ag.oldest_due_date) >= p_critical_days THEN 'critical'
                   WHEN ag.oldest_due_date IS NOT NULL AND ag.oldest_due_date < v_today THEN 'overdue'
                   WHEN ag.next_due_date = v_today THEN 'due_today'
                   WHEN ag.next_due_date IS NOT NULL AND ag.next_due_date <= v_today + p_due_soon_days THEN 'due_soon'
                   ELSE 'current'
               END AS classification,
               COALESCE(ag.invoice_count, 0) AS invoice_count,
               COALESCE(ob.opening_amount, 0) AS opening_balance
          FROM canonical_cur cb
          JOIN public.parties p
            ON p.id = cb.party_id
           AND p.deleted_at IS NULL
          LEFT JOIN public.party_categories pc ON pc.id = p.category_id
          LEFT JOIN latest_rates lr ON lr.cur = cb.currency_code
          LEFT JOIN invoice_aging ag ON ag.party_id = cb.party_id AND ag.cur = cb.currency_code
          LEFT JOIN opening_balances ob ON ob.party_id = cb.party_id AND ob.cur = cb.currency_code
         ORDER BY cb.base_balance DESC NULLS LAST,
                  CASE WHEN ag.oldest_due_date IS NOT NULL THEN (v_today - ag.oldest_due_date) ELSE 0 END DESC NULLS LAST
         LIMIT v_effective_limit
    )
    SELECT rc.party_id,
           rc.party_name,
           rc.party_phone,
           rc.category,
           rc.credit_limit,
           rc.currency_code,
           rc.outstanding_balance,
           LEAST(rc.overdue_amount, rc.outstanding_balance) AS overdue_amount,
           rc.oldest_due_date,
           rc.next_due_date,
           rc.days_overdue,
           rc.classification,
           CASE
               WHEN lr.last_reminded_at IS NOT NULL
                    AND lr.last_reminded_at >= NOW() - make_interval(days => p_reminder_window_days)
                    THEN 'reminded'
               ELSE 'needs_reminder'
           END AS reminder_status,
           lr.last_reminded_at,
           lc.last_contact_date,
           COALESCE(ps.has_broken_promise, false) AS has_broken_promise,
           COALESCE(ps.pending_promise_count, 0) AS pending_promise_count,
           COALESCE(ps.pending_promise_amount, 0) AS pending_promise_amount,
           ps.pending_promise_date,
           rc.invoice_count,
           rc.opening_balance,
           CASE
               WHEN rc.days_overdue >= v_stage_legal THEN 'legal'
               WHEN rc.days_overdue >= v_stage_visit THEN 'visit'
               WHEN rc.days_overdue >= v_stage_call  THEN 'call'
               WHEN rc.days_overdue >  p_critical_days THEN 'reminder'
               ELSE 'monitor'
           END AS escalation_stage
      FROM ranked_candidates rc
      LEFT JOIN LATERAL (
          SELECT BOOL_OR(pp.status = 'broken') AS has_broken_promise,
                 COUNT(*) FILTER (WHERE pp.status = 'pending') AS pending_promise_count,
                 SUM(pp.amount) FILTER (WHERE pp.status = 'pending') AS pending_promise_amount,
                 MIN(pp.promise_date) FILTER (WHERE pp.status = 'pending') AS pending_promise_date
            FROM public.debt_payment_promises pp
           WHERE pp.company_id = p_company_id AND pp.party_id = rc.party_id
      ) ps ON true
      LEFT JOIN LATERAL (
          SELECT ml.created_at AS last_reminded_at
            FROM public.debt_message_log ml
           WHERE ml.company_id = p_company_id AND ml.party_id = rc.party_id AND ml.status = 'sent'
           ORDER BY ml.created_at DESC LIMIT 1
      ) lr ON true
      LEFT JOIN LATERAL (
          SELECT ca.created_at AS last_contact_date
            FROM public.customer_activities ca
           WHERE ca.company_id = p_company_id AND ca.customer_id = rc.party_id
           ORDER BY ca.created_at DESC LIMIT 1
      ) lc ON true
     ORDER BY rc.sort_base_balance DESC NULLS LAST, rc.days_overdue DESC NULLS LAST;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_debt_analytics_summary(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_result JSON;
    v_allowed_branches uuid[];
    v_due_soon integer;
    v_critical integer;
    v_rem_window integer;
    v_base_currency text;
    v_is_super boolean;
    v_gross_receivables numeric := 0;
    v_collectible_receivables numeric := 0;
    v_non_collectible_receivables numeric := 0;
    v_non_collectible_count bigint := 0;
    v_total_debtors bigint := 0;
    v_collectible_debtors bigint := 0;
    v_opening_balances_total numeric := 0;
    v_pending_promises bigint := 0;
    v_pending_promises_amount numeric := 0;
    v_broken_promises bigint := 0;
    v_broken_promises_amount numeric := 0;
    v_sent_messages bigint := 0;
    v_failed_messages bigint := 0;
    v_failed_messages_24h bigint := 0;
BEGIN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    v_is_super := public.is_super_admin() OR current_user IN ('postgres', 'supabase_admin');

    IF auth.uid() IS NOT NULL THEN
        PERFORM public.fn_assert_company_access(p_company_id);
    END IF;

    SELECT c.due_soon_days, c.critical_days, c.reminder_window_days
      INTO v_due_soon, v_critical, v_rem_window
      FROM public.debt_followup_config c
     WHERE c.company_id = p_company_id
     LIMIT 1;

    v_due_soon   := COALESCE(v_due_soon, 7);
    v_critical   := COALESCE(v_critical, 30);
    v_rem_window := COALESCE(v_rem_window, 3);

    SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency::TEXT), ''), 'SAR')) INTO v_base_currency
      FROM public.companies c
     WHERE c.id = p_company_id;
    v_base_currency := COALESCE(v_base_currency, 'SAR');

    SELECT ARRAY_AGG(b) INTO v_allowed_branches
    FROM public.get_auth_branches(p_company_id) AS b;

    IF v_allowed_branches IS NULL OR ARRAY_LENGTH(v_allowed_branches, 1) = 0 THEN
        IF v_is_super THEN
            SELECT ARRAY_AGG(id) INTO v_allowed_branches FROM public.branches WHERE company_id = p_company_id;
        ELSE
            RETURN '{}'::JSON;
        END IF;
    END IF;

    IF p_branch_id IS NOT NULL THEN
        IF NOT (p_branch_id = ANY(v_allowed_branches)) AND NOT v_is_super THEN
            RETURN '{}'::JSON;
        END IF;
    END IF;

    -- 1. Canonical Reconciled Headline Receivables (exact match with Dashboard / Customers / Reports / Sales)
    SELECT
      COALESCE(ROUND(SUM(b.net_base_balance) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.net_base_balance > 0), 2), 0),
      COALESCE(ROUND(SUM(b.net_base_balance) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.is_collectible AND b.net_base_balance > 0), 2), 0),
      COALESCE(ROUND(SUM(b.net_base_balance) FILTER (WHERE b.party_type IN ('customer', 'both') AND NOT b.is_collectible AND b.net_base_balance > 0), 2), 0),
      COALESCE(COUNT(*) FILTER (WHERE b.party_type IN ('customer', 'both') AND NOT b.is_collectible AND b.net_base_balance > 0), 0),
      COALESCE(COUNT(*) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.net_base_balance > 0), 0),
      COALESCE(COUNT(*) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.is_collectible AND b.net_base_balance > 0), 0)
    INTO
      v_gross_receivables,
      v_collectible_receivables,
      v_non_collectible_receivables,
      v_non_collectible_count,
      v_total_debtors,
      v_collectible_debtors
    FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b;

    -- 2. Promises, Opening Balances & Message Logs
    SELECT
      COALESCE(COUNT(*) FILTER (WHERE pp.status = 'pending'), 0),
      COALESCE(ROUND(SUM(pp.amount) FILTER (WHERE pp.status = 'pending'), 2), 0),
      COALESCE(COUNT(*) FILTER (WHERE pp.status = 'broken'), 0),
      COALESCE(ROUND(SUM(pp.amount) FILTER (WHERE pp.status = 'broken'), 2), 0)
    INTO v_pending_promises, v_pending_promises_amount, v_broken_promises, v_broken_promises_amount
    FROM public.debt_payment_promises pp
    JOIN public.parties pt ON pt.id = pp.party_id AND pt.deleted_at IS NULL
    WHERE pp.company_id = p_company_id
      AND (p_branch_id IS NULL OR pt.branch_id = p_branch_id OR pt.branch_id IS NULL);

    SELECT
      COALESCE(COUNT(*) FILTER (WHERE ml.status = 'sent'), 0),
      COALESCE(COUNT(*) FILTER (WHERE ml.status = 'failed'), 0),
      COALESCE(COUNT(*) FILTER (WHERE ml.status = 'failed' AND ml.created_at >= NOW() - INTERVAL '24 hours'), 0)
    INTO v_sent_messages, v_failed_messages, v_failed_messages_24h
    FROM public.debt_message_log ml
    WHERE ml.company_id = p_company_id;

    WITH latest_rates AS (
        SELECT DISTINCT ON (UPPER(TRIM(er.currency_code)))
            UPPER(TRIM(er.currency_code)) AS cur,
            er.rate_to_base
        FROM public.exchange_rates er
        WHERE er.company_id = p_company_id
          AND er.effective_date <= CURRENT_DATE
        ORDER BY UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
    )
    SELECT COALESCE(ROUND(SUM(
      CASE
        WHEN UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_base_currency
          THEN CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END
        ELSE (CASE WHEN ob.direction = 'debit' THEN 1 ELSE -1 END)
             * public.fn_to_base_amount(ob.currency_code, ob.amount, lr.rate_to_base, v_base_currency)
      END
    ), 2), 0)
    INTO v_opening_balances_total
    FROM public.party_opening_balances ob
    LEFT JOIN latest_rates lr ON lr.cur = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
    WHERE ob.company_id = p_company_id
      AND (p_branch_id IS NULL OR ob.branch_id = p_branch_id OR ob.branch_id IS NULL);

    WITH dashboard_data AS (
        SELECT * FROM public.get_debt_followup_dashboard(
            p_company_id, v_due_soon, v_critical, v_rem_window, p_branch_id, 100000)
    ),
    rates AS (
        SELECT DISTINCT ON (UPPER(TRIM(er.currency_code)))
            UPPER(TRIM(er.currency_code)) AS currency_code,
            er.rate_to_base
        FROM public.exchange_rates er
        WHERE er.company_id = p_company_id
          AND er.effective_date <= CURRENT_DATE
        ORDER BY UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
    ),
    converted_debtors AS (
        SELECT
            d.*,
            public.fn_to_base_amount(d.currency_code, d.outstanding_balance, r.rate_to_base, v_base_currency) AS converted_balance,
            public.fn_to_base_amount(d.currency_code, d.overdue_amount, r.rate_to_base, v_base_currency) AS converted_overdue
        FROM dashboard_data d
        LEFT JOIN rates r ON r.currency_code = UPPER(TRIM(d.currency_code))
    ),
    currency_agg AS (
        SELECT
            cb.currency_code,
            ROUND(SUM(cb.currency_balance), 2) AS balance,
            ROUND(SUM(cb.base_balance), 2) AS base_balance,
            COUNT(DISTINCT cb.party_id) AS cnt
        FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
        WHERE cb.party_type IN ('customer', 'both')
          AND cb.currency_balance > 0
        GROUP BY cb.currency_code
    )
    SELECT json_build_object(
        'total_receivables', v_gross_receivables,
        'gross_receivables', v_gross_receivables,
        'collectible_receivables', v_collectible_receivables,
        'non_collectible_receivables', v_non_collectible_receivables,
        'non_collectible_count', v_non_collectible_count,
        'overdue_receivables',
            COALESCE((SELECT ROUND(SUM(converted_overdue), 2) FROM converted_debtors WHERE overdue_amount > 0), 0)::NUMERIC,
        'due_today',
            COALESCE((SELECT ROUND(SUM(converted_balance), 2) FROM converted_debtors WHERE classification = 'due_today'), 0)::NUMERIC,
        'opening_balances_total', v_opening_balances_total,
        'pending_promises', v_pending_promises,
        'pending_promises_amount', v_pending_promises_amount,
        'broken_promises', v_broken_promises,
        'broken_promises_amount', v_broken_promises_amount,
        'broken_promises_count', v_broken_promises,
        'sent_messages', v_sent_messages,
        'failed_messages', v_failed_messages,
        'failed_messages_24h', v_failed_messages_24h,
        'total_debtors', v_total_debtors,
        'collectible_debtors', v_collectible_debtors,
        'critical_debtors',
            (SELECT COUNT(DISTINCT party_id) FROM dashboard_data WHERE classification = 'critical'),
        'needs_reminder',
            (SELECT COUNT(DISTINCT party_id) FROM dashboard_data WHERE reminder_status = 'needs_reminder'),
        'aging',
            (SELECT json_build_array(
                json_build_object(
                    'key', 'b0_30',
                    'value', ROUND((COALESCE(SUM(GREATEST(converted_balance - converted_overdue, 0)), 0) + COALESCE(SUM(converted_overdue) FILTER (WHERE COALESCE(days_overdue, 0) <= 30), 0))::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE COALESCE(days_overdue, 0) <= 30)),
                json_build_object(
                    'key', 'b31_60',
                    'value', ROUND(COALESCE(SUM(converted_overdue) FILTER (WHERE days_overdue > 30 AND days_overdue <= 60), 0)::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE days_overdue > 30 AND days_overdue <= 60)),
                json_build_object(
                    'key', 'b61_90',
                    'value', ROUND(COALESCE(SUM(converted_overdue) FILTER (WHERE days_overdue > 60 AND days_overdue <= 90), 0)::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE days_overdue > 60 AND days_overdue <= 90)),
                json_build_object(
                    'key', 'b90_plus',
                    'value', ROUND(COALESCE(SUM(converted_overdue) FILTER (WHERE days_overdue > 90), 0)::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE days_overdue > 90))
            ) FROM converted_debtors WHERE outstanding_balance > 0),
        'by_currency',
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'currency', currency_code,
                        'currency_code', currency_code,
                        'balance', balance,
                        'base_balance', base_balance,
                        'count', cnt
                    )
                    ORDER BY CASE currency_code WHEN 'SAR' THEN 1 WHEN 'YER' THEN 2 WHEN 'USD' THEN 3 WHEN 'OMR' THEN 4 ELSE 5 END, currency_code
                )
                FROM currency_agg
            ), '[]'::JSON)
    ) INTO v_result;

    RETURN COALESCE(v_result, '{}'::JSON);
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_debt_party_overview(
  p_company_id uuid,
  p_party_id uuid
)
RETURNS TABLE(
  party_id uuid,
  party_name text,
  party_phone text,
  category text,
  credit_limit numeric,
  total_outstanding numeric,
  overdue_amount numeric,
  due_today_amount numeric,
  invoice_count bigint,
  opening_balance numeric,
  has_broken_promise boolean,
  pending_promise_count bigint,
  pending_promise_amount numeric,
  last_reminded_at timestamp with time zone,
  last_contact_date timestamp with time zone
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_today DATE := CURRENT_DATE;
  v_party_branch uuid;
  v_canonical_outstanding numeric := 0;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT p.branch_id
    INTO v_party_branch
    FROM public.parties p
   WHERE p.id = p_party_id
     AND p.company_id = p_company_id
     AND p.deleted_at IS NULL;

  IF NOT FOUND THEN RETURN; END IF;
  PERFORM public.fn_assert_branch_access(p_company_id, v_party_branch);

  SELECT COALESCE(b.net_base_balance, 0)
    INTO v_canonical_outstanding
    FROM public.fn_canonical_party_balances(p_company_id, NULL) b
   WHERE b.party_id = p_party_id;

  v_canonical_outstanding := COALESCE(v_canonical_outstanding, 0);

  RETURN QUERY
  SELECT
    p.id,
    p.name::TEXT,
    p.phone::TEXT,
    COALESCE(pc.name, 'عام')::TEXT,
    p.credit_limit,
    ROUND(v_canonical_outstanding, 2)::NUMERIC,
    LEAST(
      GREATEST(0::NUMERIC, v_canonical_outstanding),
      GREATEST(0::NUMERIC,
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.due_date < v_today THEN i.total_amount - COALESCE(i.paid_amount, 0) ELSE 0 END), 0)
        - COALESCE(SUM(CASE WHEN i.type IN ('sale_return', 'return_sale') THEN i.total_amount - COALESCE(i.paid_amount, 0) ELSE 0 END), 0)
      )
    )::NUMERIC,
    LEAST(
      GREATEST(0::NUMERIC, v_canonical_outstanding),
      GREATEST(0::NUMERIC,
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.due_date = v_today THEN i.total_amount - COALESCE(i.paid_amount, 0) ELSE 0 END), 0)
        - GREATEST(0::NUMERIC,
            COALESCE(SUM(CASE WHEN i.type IN ('sale_return', 'return_sale') THEN i.total_amount - COALESCE(i.paid_amount, 0) ELSE 0 END), 0)
            - COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.due_date < v_today THEN i.total_amount - COALESCE(i.paid_amount, 0) ELSE 0 END), 0)
          )
      )
    )::NUMERIC,
    COUNT(i.id) FILTER (WHERE i.type = 'sale'),
    COALESCE((
      SELECT SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END)
      FROM public.party_opening_balances ob
      WHERE ob.company_id = p_company_id AND ob.party_id = p_party_id
    ), 0)::NUMERIC,
    EXISTS (
      SELECT 1 FROM public.debt_payment_promises pp
      WHERE pp.company_id = p_company_id AND pp.party_id = p_party_id AND pp.status = 'broken'
    ),
    COALESCE((
      SELECT COUNT(*) FROM public.debt_payment_promises pp
      WHERE pp.company_id = p_company_id AND pp.party_id = p_party_id AND pp.status = 'pending'
    ), 0)::BIGINT,
    COALESCE((
      SELECT SUM(pp.amount) FROM public.debt_payment_promises pp
      WHERE pp.company_id = p_company_id AND pp.party_id = p_party_id AND pp.status = 'pending'
    ), 0)::NUMERIC,
    (
      SELECT ml.created_at FROM public.debt_message_log ml
      WHERE ml.company_id = p_company_id AND ml.party_id = p_party_id AND ml.status = 'sent'
      ORDER BY ml.created_at DESC LIMIT 1
    ),
    (
      SELECT ca.created_at FROM public.customer_activities ca
      WHERE ca.company_id = p_company_id AND ca.customer_id = p_party_id
      ORDER BY ca.created_at DESC LIMIT 1
    )
  FROM public.parties p
  LEFT JOIN public.party_categories pc ON pc.id = p.category_id
  LEFT JOIN public.invoices i
    ON i.party_id = p.id
   AND i.company_id = p_company_id
   AND i.type IN ('sale', 'sale_return', 'return_sale')
   AND COALESCE(LOWER(TRIM(i.payment_method)), 'credit') <> 'cash'
   AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
   AND i.status IN ('posted', 'confirmed', 'partially_paid')
   AND i.deleted_at IS NULL
  WHERE p.id = p_party_id AND p.company_id = p_company_id AND p.deleted_at IS NULL
  GROUP BY p.id, p.name, p.phone, pc.name, p.credit_limit;
END;
$function$;

-- ---------------------------------------------------------------------------
-- 5. Strict Database-Level Accounting Enforcement Triggers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_enforce_cash_invoice_settlement()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF NEW.deleted_at IS NULL
     AND NEW.type IN ('sale', 'purchase')
     AND LOWER(TRIM(COALESCE(NEW.payment_method, ''))) = 'cash'
     AND NEW.status IN ('posted', 'confirmed', 'partially_paid', 'paid')
     AND COALESCE(NEW.total_amount, 0) > 0 THEN
    NEW.paid_amount := NEW.total_amount;
    NEW.status := 'paid';
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_a_enforce_cash_invoice_settlement ON public.invoices;
CREATE TRIGGER trg_a_enforce_cash_invoice_settlement
  BEFORE INSERT OR UPDATE ON public.invoices
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_enforce_cash_invoice_settlement();

CREATE OR REPLACE FUNCTION public.fn_enforce_journal_line_accounting_policy()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_base_currency text := 'SAR';
  v_net_base numeric;
BEGIN
  IF COALESCE(NEW.debit_amount, 0) < 0 OR COALESCE(NEW.credit_amount, 0) < 0 THEN
    RAISE EXCEPTION 'accounting_policy_violation: لا يُسمح بقيم مدينة أو دائنة سالبة في سطور القيود'
      USING ERRCODE = '23514';
  END IF;

  IF COALESCE(NEW.debit_amount, 0) > 0 AND COALESCE(NEW.credit_amount, 0) > 0 THEN
    RAISE EXCEPTION 'accounting_policy_violation: لا يجوز أن يحمل سطر القيد الواحد قيمة مدينة ودائنة معاً'
      USING ERRCODE = '23514';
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

DROP TRIGGER IF EXISTS trg_a_enforce_journal_line_accounting_policy ON public.journal_entry_lines;
CREATE TRIGGER trg_a_enforce_journal_line_accounting_policy
  BEFORE INSERT OR UPDATE ON public.journal_entry_lines
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_enforce_journal_line_accounting_policy();

-- ---------------------------------------------------------------------------
-- 6. Automated Accounting Consistency & Parity Audit RPC
-- ---------------------------------------------------------------------------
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
  v_view_rec numeric := 0;
  v_dash_pay numeric := 0;
  v_totals_pay numeric := 0;
  v_rep_pay numeric := 0;
  v_view_pay numeric := 0;
  v_max_rec_var numeric := 0;
  v_max_pay_var numeric := 0;
  v_suppliers_in_followup integer := 0;
  v_legacy_cash_posted integer := 0;
  v_report_debts_overloads integer := 0;
  v_unbalanced_journals integer := 0;
  v_collectible_rec numeric := 0;
  v_non_collectible_rec numeric := 0;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  v_dash := public.get_dashboard_summary(p_company_id, v_branch, NULL, NULL);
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

  SELECT
    COALESCE(ROUND(SUM(pb.balance) FILTER (WHERE pb.type IN ('customer', 'both') AND pb.balance > 0), 2), 0),
    COALESCE(ROUND(SUM(ABS(pb.balance)) FILTER (WHERE pb.type IN ('supplier', 'both') AND pb.balance < 0), 2), 0)
  INTO v_view_rec, v_view_pay
  FROM public.party_balances pb
  JOIN public.parties p ON p.id = pb.party_id
  WHERE pb.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (v_branch IS NULL OR p.branch_id = v_branch OR p.branch_id IS NULL);

  v_dash_pay := COALESCE((v_dash ->> 'total_supplier_debts')::numeric, 0);
  v_totals_pay := COALESCE((v_totals ->> 'total_supplier_debts')::numeric, 0);
  v_rep_pay := COALESCE((v_rep -> 'summary' ->> 'payables')::numeric, 0);

  IF v_branch IS NULL THEN
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  ELSE
    -- get_customer_stats uses user-default branch (NULL when admin), so compare branch-scoped RPCs when v_branch IS NOT NULL
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  END IF;

  SELECT COUNT(*)::integer
    INTO v_suppliers_in_followup
    FROM public.get_debt_followup_dashboard(p_company_id, 7, 30, 3, v_branch, 100000) d
    JOIN public.parties p ON p.id = d.party_id
   WHERE p.type = 'supplier';

  SELECT COUNT(*)::integer
    INTO v_legacy_cash_posted
    FROM public.invoices i
   WHERE i.company_id = p_company_id
     AND i.deleted_at IS NULL
     AND i.type = 'sale'
     AND LOWER(TRIM(COALESCE(i.payment_method, ''))) = 'cash'
     AND i.status = 'posted';

  SELECT COUNT(*)::integer
    INTO v_report_debts_overloads
    FROM pg_proc pr
    JOIN pg_namespace ns ON ns.oid = pr.pronamespace
   WHERE ns.nspname = 'public' AND pr.proname = 'report_debts';

  SELECT COUNT(*)::integer
    INTO v_unbalanced_journals
    FROM (
      SELECT je.id
      FROM public.journal_entries je
      JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id AND jel.deleted_at IS NULL
      WHERE je.company_id = p_company_id
        AND je.deleted_at IS NULL
        AND je.status = 'posted'
      GROUP BY je.id
      HAVING ABS(SUM(jel.debit_amount - jel.credit_amount)) > 0.05
    ) ub;

  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'branch_id', v_branch,
    'receivables', jsonb_build_object(
      'dashboard_summary', v_dash_rec,
      'dashboard_totals', v_totals_rec,
      'customer_stats', v_cust_rec,
      'report_debts', v_rep_rec,
      'sales_stats_summary', v_sales_rec,
      'debt_analytics_summary', v_debt_rec,
      'party_balances_view', v_view_rec,
      'collectible_receivables', v_collectible_rec,
      'non_collectible_receivables', v_non_collectible_rec,
      'collectible_split_matches', (ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)),
      'max_variance', v_max_rec_var
    ),
    'payables', jsonb_build_object(
      'dashboard_summary', v_dash_pay,
      'dashboard_totals', v_totals_pay,
      'report_debts', v_rep_pay,
      'party_balances_view', v_view_pay,
      'max_variance', v_max_pay_var
    ),
    'checks', jsonb_build_object(
      'suppliers_in_debt_followup_count', v_suppliers_in_followup,
      'report_debts_overload_count', v_report_debts_overloads,
      'unbalanced_posted_journals_count', v_unbalanced_journals,
      'legacy_unpaid_cash_invoices_count', v_legacy_cash_posted
    ),
    'is_consistent', (
      v_max_rec_var = 0
      AND v_max_pay_var = 0
      AND v_suppliers_in_followup = 0
      AND v_report_debts_overloads = 1
      AND ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)
    )
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- 7. Strict Execution Permissions
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.fn_canonical_party_balances(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_balances(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_party_currencies_by_company(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_currencies_by_company(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_party_balances_by_company(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_balances_by_company(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_dashboard_totals(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_totals(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_customer_stats(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_stats(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.report_debts(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_debts(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_sales_stats_summary(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_sales_stats_summary(uuid, uuid, date, date) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_debt_followup_dashboard(uuid, integer, integer, integer, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_followup_dashboard(uuid, integer, integer, integer, uuid, integer) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_debt_analytics_summary(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_analytics_summary(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_debt_party_overview(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_party_overview(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.audit_accounting_consistency(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.audit_accounting_consistency(uuid, uuid) TO authenticated, service_role;
