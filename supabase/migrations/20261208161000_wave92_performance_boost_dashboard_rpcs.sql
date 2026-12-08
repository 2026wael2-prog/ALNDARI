-- =============================================================================
-- Wave 92: Deep Performance Boost for Dashboard & Financial RPCs
-- Measured baseline (live DB):
--   - get_dashboard_summary: 4,185 ms
--   - get_top_selling_products (365d): 2,802 ms
--   - get_sales_chart_data (30d): 1,282 ms
-- Optimizations (100% identical financial results, zero signature changes):
--   1. Push date/status/type filters into WHERE clauses + MATERIALIZED CTEs in
--      get_dashboard_summary and get_sales_chart_data (eliminates full-table scans
--      of 86k invoices, 17k payments, and 276k journal_entry_lines).
--   2. Two-stage TOP-N aggregation in get_top_selling_products so revenue/COGS
--      math runs ONLY for the top N products instead of all 43k products.
-- =============================================================================

-- 1) Optimized get_dashboard_summary (pushes all filters to WHERE + materialized small CTEs)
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
    vc                     uuid;
    v_target_branch        uuid;
    v_from                 date := COALESCE(p_date_from, '1900-01-01'::date);
    v_to                   date := COALESCE(p_date_to, '2999-12-31'::date);
    v_total_debts          numeric := 0;
    v_total_supplier_debts numeric := 0;
    v_total_cogs           numeric := 0;
    v_out_of_stock_count   bigint := 0;
    v_low_stock_count      bigint := 0;
    v_negative_stock_count bigint := 0;
    v_total_sales          numeric := 0;
    v_total_purchases      numeric := 0;
    v_invoice_count        bigint := 0;
    v_receipt_bonds        numeric := 0;
    v_payment_bonds        numeric := 0;
    v_total_expenses       numeric := 0;
BEGIN
    vc := public.verify_company_access(p_company_id);
    v_target_branch := public.fn_resolve_authorized_branch(vc, p_branch_id);

    -- 1. Canonical party balances
    SELECT
      COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('customer', 'both') AND b.net_base_balance > 0 THEN b.net_base_balance ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('supplier', 'both') AND b.net_base_balance < 0 THEN ABS(b.net_base_balance) ELSE 0 END), 2), 0)
    INTO v_total_debts, v_total_supplier_debts
    FROM public.fn_canonical_party_balances(vc, v_target_branch) b;

    -- 2. Single materialized scan of period invoices for BOTH sales/purchases summary AND COGS
    WITH period_invoices AS MATERIALIZED (
      SELECT
        i.id,
        i.type,
        i.currency_code,
        i.total_amount,
        i.exchange_rate
      FROM public.invoices i
      WHERE i.company_id = vc
        AND i.deleted_at IS NULL
        AND i.status IN ('posted', 'paid', 'confirmed', 'partially_paid')
        AND i.type IN ('sale', 'sale_return', 'return_sale', 'purchase', 'purchase_return', 'return_purchase')
        AND i.issue_date BETWEEN v_from AND v_to
        AND (v_target_branch IS NULL OR i.branch_id = v_target_branch)
    ),
    inv_agg AS (
      SELECT
        COALESCE(ROUND(SUM(CASE
          WHEN pi.type = 'sale' THEN public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
          WHEN pi.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
          ELSE 0 END), 2), 0) AS total_sales,
        COALESCE(ROUND(SUM(CASE
          WHEN pi.type = 'purchase' THEN public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
          WHEN pi.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
          ELSE 0 END), 2), 0) AS total_purchases,
        COUNT(*) FILTER (WHERE pi.type = 'sale') AS invoice_count
      FROM period_invoices pi
    ),
    cogs_agg AS (
      SELECT COALESCE(ROUND(SUM(
        CASE
          WHEN pi.type = 'sale' THEN
            public.fn_effective_line_cogs_base(pi.currency_code, pi.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          WHEN pi.type IN ('sale_return', 'return_sale') THEN
            -public.fn_effective_line_cogs_base(pi.currency_code, pi.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          ELSE 0
        END
      ), 2), 0) AS total_cogs
      FROM period_invoices pi
      JOIN public.invoice_items ii ON ii.invoice_id = pi.id
      LEFT JOIN public.products p ON p.id = ii.product_id
      WHERE pi.type IN ('sale', 'sale_return', 'return_sale')
    )
    SELECT ia.total_sales, ia.total_purchases, ia.invoice_count, ca.total_cogs
    INTO v_total_sales, v_total_purchases, v_invoice_count, v_total_cogs
    FROM inv_agg ia CROSS JOIN cogs_agg ca;

    -- 3. Stock status counts
    WITH branch_stock AS (
      SELECT
        ps.product_id,
        COALESCE(SUM(ps.quantity), 0) AS total_qty
      FROM public.product_stock ps
      WHERE ps.company_id = vc
        AND (
          v_target_branch IS NULL
          OR ps.warehouse_id IN (
            SELECT w.id FROM public.warehouses w
            WHERE w.company_id = vc
              AND w.branch_id = v_target_branch
              AND w.deleted_at IS NULL
          )
        )
      GROUP BY ps.product_id
    )
    SELECT
      COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) <= 0),
      COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) > 0 AND COALESCE(bs.total_qty, 0) <= COALESCE(NULLIF(p.min_stock_level, 0)::numeric, 5)),
      COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) < 0)
    INTO v_out_of_stock_count, v_low_stock_count, v_negative_stock_count
    FROM public.products p
    LEFT JOIN branch_stock bs ON bs.product_id = p.id
    WHERE p.company_id = vc
      AND p.status = 'active'
      AND p.deleted_at IS NULL;

    -- 4. Payments summary (date & type pushed into WHERE)
    SELECT
      COALESCE(ROUND(SUM(CASE WHEN p.type = 'receipt'
        THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN p.type IN ('disbursement', 'payment')
        THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0)
    INTO v_receipt_bonds, v_payment_bonds
    FROM public.payments p
    WHERE p.company_id = vc
      AND p.status = 'posted'
      AND p.deleted_at IS NULL
      AND p.type IN ('receipt', 'disbursement', 'payment')
      AND p.payment_date BETWEEN v_from AND v_to
      AND (v_target_branch IS NULL OR p.branch_id = v_target_branch);

    -- 5. Expenses summary (materialized expense accounts + company_id filter on jel)
    WITH exp_accounts AS MATERIALIZED (
      SELECT a.id
      FROM public.accounts a
      WHERE a.company_id = vc
        AND a.deleted_at IS NULL
        AND a.code <> 'MZ-121556'
        AND (
          (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
          OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
        )
    )
    SELECT COALESCE(ROUND(SUM(jel.debit_amount - jel.credit_amount), 2), 0)
    INTO v_total_expenses
    FROM exp_accounts ea
    JOIN public.journal_entry_lines jel ON jel.account_id = ea.id AND jel.company_id = vc AND jel.deleted_at IS NULL
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE je.company_id = vc
      AND je.deleted_at IS NULL
      AND je.status = 'posted'
      AND COALESCE(je.reference_type, '') NOT IN (
        'opening', 'opening_balance', 'closing', 'closing_entry',
        'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal'
      )
      AND je.entry_date BETWEEN v_from AND v_to
      AND (v_target_branch IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch);

    RETURN jsonb_build_object(
      'total_sales', v_total_sales,
      'total_purchases', v_total_purchases,
      'total_expenses', v_total_expenses,
      'total_cogs', v_total_cogs,
      'gross_profit', ROUND(v_total_sales - v_total_cogs, 2),
      'receipt_bonds', v_receipt_bonds,
      'payment_bonds', v_payment_bonds,
      'total_debts', v_total_debts,
      'total_supplier_debts', v_total_supplier_debts,
      'invoice_count', v_invoice_count,
      'out_of_stock_count', v_out_of_stock_count,
      'low_stock_count', v_low_stock_count,
      'negative_stock_count', v_negative_stock_count
    );
END;
$function$;

-- 3) Optimized get_sales_chart_data (single materialized period_invoices + exp_accounts)
CREATE OR REPLACE FUNCTION public.get_sales_chart_data(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS TABLE(name text, date date, value numeric, sales numeric, purchases numeric, expenses numeric, profit numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  vc     uuid;
  v_from date := COALESCE(p_date_from, (CURRENT_DATE - INTERVAL '30 days')::date);
  v_to   date := COALESCE(p_date_to, CURRENT_DATE);
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  vc := public.verify_company_access(p_company_id);

  RETURN QUERY
  WITH days AS (
    SELECT d::date AS dt
    FROM generate_series(v_from, v_to, '1 day'::interval) d
  ),
  period_invoices AS MATERIALIZED (
    SELECT
      i.id,
      i.issue_date,
      i.type,
      i.currency_code,
      i.total_amount,
      i.exchange_rate
    FROM public.invoices i
    WHERE i.company_id = vc
      AND i.deleted_at IS NULL
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.type IN ('sale', 'sale_return', 'return_sale', 'purchase', 'purchase_return', 'return_purchase')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
  ),
  inv_daily AS (
    SELECT
      pi.issue_date,
      COALESCE(SUM(CASE
        WHEN pi.type = 'sale' THEN public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
        WHEN pi.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
        ELSE 0
      END), 0) AS daily_sales,
      COALESCE(SUM(CASE
        WHEN pi.type = 'purchase' THEN public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
        WHEN pi.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(pi.currency_code, pi.total_amount, pi.exchange_rate)
        ELSE 0
      END), 0) AS daily_purchases
    FROM period_invoices pi
    GROUP BY pi.issue_date
  ),
  cogs_daily AS (
    SELECT
      pi.issue_date,
      COALESCE(SUM(
        CASE
          WHEN pi.type = 'sale' THEN
            public.fn_effective_line_cogs_base(pi.currency_code, pi.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          WHEN pi.type IN ('sale_return', 'return_sale') THEN
            -public.fn_effective_line_cogs_base(pi.currency_code, pi.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          ELSE 0
        END
      ), 0) AS daily_cogs
    FROM period_invoices pi
    JOIN public.invoice_items ii ON ii.invoice_id = pi.id
    LEFT JOIN public.products p ON p.id = ii.product_id
    WHERE pi.type IN ('sale', 'sale_return', 'return_sale')
    GROUP BY pi.issue_date
  ),
  exp_accounts AS MATERIALIZED (
    SELECT a.id
    FROM public.accounts a
    WHERE a.company_id = vc
      AND a.deleted_at IS NULL
      AND a.code <> 'MZ-121556'
      AND (
        (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
        OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
      )
  ),
  exp_daily AS (
    SELECT
      je.entry_date AS expense_date,
      COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) AS daily_expenses
    FROM exp_accounts ea
    JOIN public.journal_entry_lines jel ON jel.account_id = ea.id AND jel.company_id = vc AND jel.deleted_at IS NULL
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE je.company_id = vc
      AND je.deleted_at IS NULL
      AND je.status = 'posted'
      AND COALESCE(je.reference_type, '') NOT IN (
        'opening', 'opening_balance', 'closing', 'closing_entry',
        'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal'
      )
      AND je.entry_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
    GROUP BY je.entry_date
  )
  SELECT
    to_char(d.dt, 'YYYY-MM-DD')                                                 AS name,
    d.dt                                                                        AS date,
    ROUND(COALESCE(inv.daily_sales, 0), 2)                                      AS value,
    ROUND(COALESCE(inv.daily_sales, 0), 2)                                      AS sales,
    GREATEST(ROUND(COALESCE(inv.daily_purchases, 0), 2), 0)                     AS purchases,
    GREATEST(ROUND(COALESCE(exp.daily_expenses, 0), 2), 0)                      AS expenses,
    ROUND(COALESCE(inv.daily_sales, 0) - COALESCE(cg.daily_cogs, 0), 2)         AS profit
  FROM days d
  LEFT JOIN inv_daily inv ON inv.issue_date = d.dt
  LEFT JOIN cogs_daily cg ON cg.issue_date = d.dt
  LEFT JOIN exp_daily exp ON exp.expense_date = d.dt
  ORDER BY d.dt ASC;
END;
$function$;

-- 4) Two-stage TOP-N get_top_selling_products (computes COGS ONLY for the top N products)
CREATE OR REPLACE FUNCTION public.get_top_selling_products(
  p_company_id uuid,
  p_limit integer DEFAULT 10,
  p_days integer DEFAULT 30,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(id uuid, name_ar text, sku text, category_id uuid, total_sold numeric, total_revenue numeric, total_cost numeric, gross_profit numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  RETURN QUERY
  WITH recent_invoices AS MATERIALIZED (
    SELECT inv.id, inv.currency_code, inv.exchange_rate
    FROM public.invoices inv
    WHERE inv.company_id = p_company_id
      AND inv.type = 'sale'
      AND inv.status IN ('posted', 'paid', 'partially_paid')
      AND inv.deleted_at IS NULL
      AND inv.issue_date >= CURRENT_DATE - p_days
      AND (p_branch_id IS NULL OR inv.branch_id = p_branch_id)
  ),
  top_ids AS MATERIALIZED (
    SELECT
      ii.product_id,
      SUM(ii.quantity)::numeric AS total_sold
    FROM recent_invoices ri
    JOIN public.invoice_items ii ON ii.invoice_id = ri.id
    WHERE ii.company_id = p_company_id
      AND ii.product_id IS NOT NULL
    GROUP BY ii.product_id
    ORDER BY total_sold DESC
    LIMIT p_limit
  ),
  top_metrics AS (
    SELECT
      ti.product_id,
      ti.total_sold,
      ROUND(SUM(public.fn_to_base_amount(ri.currency_code, ii.total, ri.exchange_rate)), 2)::numeric AS total_revenue,
      ROUND(SUM(public.fn_effective_line_cogs_base(
        ri.currency_code, ri.exchange_rate, ii.quantity, ii.total, ii.cost_price, prd.cost_price, prd.purchase_price
      )), 2)::numeric AS total_cost
    FROM top_ids ti
    JOIN public.products prd ON prd.id = ti.product_id
    JOIN public.invoice_items ii ON ii.product_id = ti.product_id AND ii.company_id = p_company_id
    JOIN recent_invoices ri ON ri.id = ii.invoice_id
    GROUP BY ti.product_id, ti.total_sold
  )
  SELECT
    p.id,
    p.name_ar,
    p.sku,
    p.category_id,
    t.total_sold,
    t.total_revenue,
    t.total_cost,
    ROUND(t.total_revenue - t.total_cost, 2)::numeric AS gross_profit
  FROM top_metrics t
  JOIN public.products p ON p.id = t.product_id
  ORDER BY t.total_sold DESC;
END;
$function$;
