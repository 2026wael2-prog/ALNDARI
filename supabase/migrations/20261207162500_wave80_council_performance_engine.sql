-- ============================================================================
-- Wave 80: Council of Wise Men Performance Engine (Backend Postgres Speedup)
-- ============================================================================
-- 1. Covering partial indexes on journal_entry_lines & invoices for Index-Only
--    scans per (company_id, branch_id).
-- 2. Rewrite fn_canonical_party_currency_balances to use Index-Sargable branch
--    predicates (jel.branch_id = v_target_branch UNION ALL tiny null-branch set)
--    preserving 100% identical accounting results (max_variance = 0).
-- 3. Optimize get_warehouses_with_stats: filter branch warehouses BEFORE
--    aggregating product_stock and replace COUNT(DISTINCT) with COUNT(*)
--    (uq_product_stock_per_warehouse guarantees uniqueness), eliminating disk spill.
-- 4. Enrich get_party_currencies_by_branch_json with base_balance so the frontend
--    fetches both currency breakdown & total base balance in ONE single RPC call.
-- ============================================================================

-- 1) Covering Partial Indexes
CREATE INDEX IF NOT EXISTS idx_jel_party_branch_cov
  ON public.journal_entry_lines (company_id, branch_id, party_id)
  INCLUDE (account_id, journal_entry_id, currency_code, debit_amount, credit_amount, foreign_amount, exchange_rate)
  WHERE deleted_at IS NULL AND party_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_jel_party_null_branch
  ON public.journal_entry_lines (company_id, party_id)
  INCLUDE (account_id, journal_entry_id, currency_code, debit_amount, credit_amount, foreign_amount, exchange_rate)
  WHERE deleted_at IS NULL AND party_id IS NOT NULL AND branch_id IS NULL;

CREATE INDEX IF NOT EXISTS idx_invoices_comp_branch_date_cov
  ON public.invoices (company_id, branch_id, issue_date DESC, created_at DESC)
  INCLUDE (id, invoice_number, type, total_amount, currency_code, party_id, status)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_product_stock_wh_cov
  ON public.product_stock (company_id, warehouse_id, product_id)
  INCLUDE (quantity, weighted_avg_cost);

-- 2) Index-Sargable fn_canonical_party_currency_balances (exact same signature & output)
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
  ar_ap_accounts AS MATERIALIZED (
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
  scoped_jel AS (
    -- Fast Index-Only / Index-Sargable path when branch_id is populated (99.98% of rows)
    SELECT
      jel.party_id,
      jel.account_id,
      jel.journal_entry_id,
      jel.currency_code,
      jel.debit_amount,
      jel.credit_amount,
      jel.foreign_amount,
      jel.exchange_rate,
      je.entry_date
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND (v_target_branch IS NULL OR jel.branch_id = v_target_branch)
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')

    UNION ALL

    -- Tiny fallback path for the ~21 legacy lines where jel.branch_id IS NULL
    SELECT
      jel.party_id,
      jel.account_id,
      jel.journal_entry_id,
      jel.currency_code,
      jel.debit_amount,
      jel.credit_amount,
      jel.foreign_amount,
      jel.exchange_rate,
      je.entry_date
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN public.parties pt ON pt.id = jel.party_id AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
    WHERE v_target_branch IS NOT NULL
      AND jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND jel.branch_id IS NULL
      AND COALESCE(je.branch_id, pt.branch_id) = v_target_branch
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
  ),
  journal_by_cur AS (
    SELECT
      s.party_id,
      UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency)) AS cur,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(s.foreign_amount, 0) <> 0 THEN
            CASE WHEN s.debit_amount >= s.credit_amount THEN ABS(s.foreign_amount) ELSE -ABS(s.foreign_amount) END
          WHEN UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(s.exchange_rate, 0) > 0 THEN
            CASE
              WHEN s.debit_amount >= s.credit_amount THEN
                public.fn_from_base_amount(UPPER(TRIM(s.currency_code)), s.debit_amount - s.credit_amount, s.exchange_rate)
              ELSE
                -public.fn_from_base_amount(UPPER(TRIM(s.currency_code)), s.credit_amount - s.debit_amount, s.exchange_rate)
            END
          ELSE
            s.debit_amount - s.credit_amount
        END
      ) AS cur_bal,
      COUNT(*)::integer AS tx_count,
      MAX(s.entry_date) AS last_date
    FROM scoped_jel s
    JOIN ar_ap_accounts aa ON aa.id = s.account_id
    GROUP BY s.party_id, UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency))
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
  LEFT JOIN latest_rates lr ON lr.cur = g.cur;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) TO authenticated, service_role;

-- 3) Enrich get_party_currencies_by_branch_json with base_balance (same signature)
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
        'base_balance', c.base_balance,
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

REVOKE ALL ON FUNCTION public.get_party_currencies_by_branch_json(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_currencies_by_branch_json(uuid, uuid) TO authenticated, service_role;

-- 4) Optimize get_warehouses_with_stats (filter branch warehouses FIRST, COUNT(*) instead of COUNT(DISTINCT))
CREATE OR REPLACE FUNCTION public.get_warehouses_with_stats(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  id uuid,
  name_ar text,
  location text,
  "itemCount" bigint,
  "totalStock" numeric,
  "stockValue" numeric
)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  RETURN QUERY
  WITH target_wh AS (
    SELECT w.id, w.name_ar, w.location, w.is_primary
    FROM public.warehouses w
    WHERE w.company_id = p_company_id
      AND w.deleted_at IS NULL
      AND (p_branch_id IS NULL OR w.branch_id = p_branch_id)
  ),
  wh_stats AS (
    SELECT
      ps.warehouse_id,
      COUNT(*)::bigint AS item_count,
      COALESCE(SUM(ps.quantity), 0) AS total_stock,
      COALESCE(SUM(ps.quantity * COALESCE(ps.weighted_avg_cost, p.cost_price, 0)), 0) AS stock_val
    FROM public.product_stock ps
    JOIN target_wh tw ON tw.id = ps.warehouse_id
    LEFT JOIN public.products p
      ON p.id = ps.product_id
     AND p.company_id = p_company_id
     AND p.deleted_at IS NULL
    WHERE ps.company_id = p_company_id
    GROUP BY ps.warehouse_id
  )
  SELECT
    tw.id,
    tw.name_ar,
    tw.location,
    COALESCE(s.item_count, 0::bigint) AS "itemCount",
    COALESCE(s.total_stock, 0::numeric) AS "totalStock",
    COALESCE(s.stock_val, 0::numeric) AS "stockValue"
  FROM target_wh tw
  LEFT JOIN wh_stats s ON s.warehouse_id = tw.id
  ORDER BY tw.is_primary DESC, tw.name_ar;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_warehouses_with_stats(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_warehouses_with_stats(uuid, uuid) TO authenticated, service_role;

ANALYZE public.journal_entry_lines;
ANALYZE public.invoices;
ANALYZE public.product_stock;
