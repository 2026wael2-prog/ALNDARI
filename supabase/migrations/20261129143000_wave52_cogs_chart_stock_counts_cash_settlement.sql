-- ============================================================================
-- Wave 52: COGS & Profit Reconciliation, Sales Chart Profit Alignment,
--          True Server-Side Stock Health Counts, & Cash Invoice Settlement
-- Date: 2026-11-29
-- ============================================================================

-- 1) Upgrade fn_effective_line_cogs_base:
--    - Eliminates the >500 YER threshold blind spot (YER costs <= 500 were treated as SAR!)
--    - Corrects legacy SAR/YER lines where invoice_items.cost_price was mistakenly stamped
--      equal to selling unit_price while product master cost_price/purchase_price is lower.
CREATE OR REPLACE FUNCTION public.fn_effective_line_cogs_base(
  p_currency_code text,
  p_exchange_rate numeric,
  p_quantity numeric,
  p_line_total numeric,
  p_item_cost_price numeric,
  p_product_cost_price numeric,
  p_product_purchase_price numeric DEFAULT 0
)
RETURNS numeric
LANGUAGE plpgsql
IMMUTABLE PARALLEL SAFE
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_qty            numeric := COALESCE(p_quantity, 0);
  v_abs_qty        numeric := ABS(v_qty);
  v_curr           text    := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  v_line_rev_base  numeric := public.fn_to_base_amount(v_curr, COALESCE(p_line_total, 0), p_exchange_rate);
  v_unit_rev_base  numeric := CASE WHEN v_abs_qty > 0 THEN v_line_rev_base / v_abs_qty ELSE 0 END;
  v_prod_cost      numeric := COALESCE(NULLIF(p_product_cost_price, 0), NULLIF(p_product_purchase_price, 0), 0);
  v_item_cost      numeric := COALESCE(p_item_cost_price, 0);
  v_converted_cost numeric;
BEGIN
  IF v_qty = 0 THEN
    RETURN 0;
  END IF;

  IF v_item_cost > 0 THEN
    IF v_curr = 'SAR' THEN
      -- Legacy SAR rows stamped with cost_price = selling unit_price: use real product master cost
      IF v_prod_cost > 0 AND v_unit_rev_base > 0
         AND ABS(v_item_cost - v_unit_rev_base) < 0.01
         AND v_prod_cost < v_unit_rev_base THEN
        RETURN ROUND(v_prod_cost * v_qty, 4);
      ELSIF v_prod_cost > 0 AND v_unit_rev_base > 0
         AND v_item_cost > v_unit_rev_base * 3
         AND v_prod_cost <= v_unit_rev_base * 1.5 THEN
        RETURN ROUND(v_prod_cost * v_qty, 4);
      ELSE
        RETURN ROUND(v_item_cost * v_qty, 4);
      END IF;
    END IF;

    -- Foreign currency (e.g. YER / OMR):
    -- Case A: item cost already stored in base SAR near product master cost (and not mistakenly equal to selling price)
    IF v_prod_cost > 0
       AND ABS(v_item_cost - v_prod_cost) / GREATEST(v_prod_cost, 1) < 2
       AND NOT (v_unit_rev_base > 0 AND ABS(v_item_cost - v_unit_rev_base) < 0.01 AND v_prod_cost < v_unit_rev_base) THEN
      RETURN ROUND(v_item_cost * v_qty, 4);
    -- Case B: item cost stored in foreign document currency (e.g. YER > 2x SAR revenue, even if <= 500)
    ELSIF v_line_rev_base > 0 AND (v_item_cost * v_abs_qty) > (v_line_rev_base * 2) THEN
      v_converted_cost := public.fn_to_base_amount(v_curr, v_item_cost, p_exchange_rate);
      IF v_prod_cost > 0 AND v_unit_rev_base > 0
         AND ABS(v_converted_cost - v_unit_rev_base) < 0.05
         AND v_prod_cost < v_unit_rev_base THEN
        RETURN ROUND(v_prod_cost * v_qty, 4);
      ELSE
        RETURN ROUND(v_converted_cost * v_qty, 4);
      END IF;
    -- Case C: item cost already in base SAR, but mistakenly stamped equal to selling unit price
    ELSIF v_prod_cost > 0 AND v_unit_rev_base > 0
       AND ABS(v_item_cost - v_unit_rev_base) < 0.01
       AND v_prod_cost < v_unit_rev_base THEN
      RETURN ROUND(v_prod_cost * v_qty, 4);
    ELSE
      RETURN ROUND(v_item_cost * v_qty, 4);
    END IF;
  END IF;

  IF v_prod_cost > 0 THEN
    RETURN ROUND(v_prod_cost * v_qty, 4);
  END IF;

  RETURN ROUND(v_line_rev_base * 0.80, 4);
END;
$function$;

-- 2) Upgrade get_sales_chart_data:
--    Computes real daily gross profit (daily_sales - daily_cogs) using the exact same
--    filters and currency conversion as get_dashboard_summary, instead of sales - purchases.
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
  inv_daily AS (
    SELECT
      i.issue_date,
      COALESCE(SUM(CASE
        WHEN i.type = 'sale' THEN public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        WHEN i.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        ELSE 0
      END), 0) AS daily_sales,
      COALESCE(SUM(CASE
        WHEN i.type = 'purchase' THEN public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        WHEN i.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        ELSE 0
      END), 0) AS daily_purchases
    FROM public.invoices i
    WHERE i.company_id = vc
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
      AND i.deleted_at IS NULL
    GROUP BY i.issue_date
  ),
  cogs_daily AS (
    SELECT
      i.issue_date,
      COALESCE(SUM(
        CASE
          WHEN i.type = 'sale' THEN
            public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          WHEN i.type IN ('sale_return', 'return_sale') THEN
            -public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          ELSE 0
        END
      ), 0) AS daily_cogs
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.products p ON p.id = ii.product_id
    WHERE i.company_id = vc
      AND i.deleted_at IS NULL
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    GROUP BY i.issue_date
  ),
  exp_daily AS (
    SELECT
      e.expense_date,
      COALESCE(SUM(
        public.fn_to_base_amount(e.currency_code, e.amount, e.exchange_rate)
      ), 0) AS daily_expenses
    FROM public.expenses e
    WHERE e.company_id = vc
      AND e.status IN ('posted', 'paid')
      AND e.expense_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND e.deleted_at IS NULL
    GROUP BY e.expense_date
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

-- 3) Upgrade get_dashboard_summary:
--    Uses upgraded fn_effective_line_cogs_base and exposes exact server-side
--    out_of_stock_count / low_stock_count / negative_stock_count alongside all existing keys.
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
    vc                    uuid;
    v_target_branch       uuid;
    v_total_debts         numeric := 0;
    v_total_supplier_debts numeric := 0;
    v_total_cogs          numeric := 0;
    v_out_of_stock_count  bigint := 0;
    v_low_stock_count     bigint := 0;
    v_negative_stock_count bigint := 0;
    v_res                 jsonb;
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

    -- True server-side stock health counts (never capped at LIMIT 50)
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
      'invoice_count', inv.invoice_count,
      'out_of_stock_count', v_out_of_stock_count,
      'low_stock_count', v_low_stock_count,
      'negative_stock_count', v_negative_stock_count
    ) INTO v_res
    FROM inv_summary inv CROSS JOIN pay_summary pay CROSS JOIN exp_summary exp;

    RETURN v_res;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_effective_line_cogs_base(text, numeric, numeric, numeric, numeric, numeric, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_effective_line_cogs_base(text, numeric, numeric, numeric, numeric, numeric, numeric) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_sales_chart_data(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_sales_chart_data(uuid, uuid, date, date) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) TO authenticated, service_role;

-- 4) Backfill historical cash invoices whose paid_amount/status drifted before fn_enforce_cash_invoice_settlement trigger
DO $$
BEGIN
  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET
    paid_amount = total_amount,
    status = 'paid'
  WHERE deleted_at IS NULL
    AND type IN ('sale', 'purchase')
    AND LOWER(TRIM(COALESCE(payment_method, ''))) = 'cash'
    AND status IN ('posted', 'confirmed', 'partially_paid', 'paid')
    AND COALESCE(total_amount, 0) > 0
    AND (COALESCE(paid_amount, 0) < total_amount - 0.01 OR status <> 'paid');
END;
$$;
