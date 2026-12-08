-- =============================================================================
-- Wave 90: Normalize Raw YER Prices Stored in SAR Product Price Columns
-- Fixes three historical currency-leakage buckets in public.products:
--   1. cost_price matching a raw YER invoice unit_price (>= 500)
--   2. sale_price matching a raw YER invoice unit_price (>= 500)
--   3. Legacy purchase_price stored in raw YER (>= 20x SAR cost_price)
-- Strictly preserves genuine high-value SAR items (e.g. engines, differentials).
-- =============================================================================

DO $$
DECLARE
  v_cost_fixed  integer := 0;
  v_sale_fixed  integer := 0;
  v_purch_fixed integer := 0;
BEGIN
  -- 1) Normalize cost_price where it matches a raw YER invoice unit_price
  WITH yer_cost_match AS (
    SELECT DISTINCT ON (p.id)
      p.id,
      p.cost_price AS old_cost,
      p.purchase_price AS old_purch,
      i.type AS yer_type,
      public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, 'SAR') AS yer_base_price
    FROM public.products p
    JOIN public.invoice_items ii ON ii.product_id = p.id
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE p.deleted_at IS NULL
      AND i.currency_code = 'YER'
      AND i.status <> 'void'
      AND ii.unit_price >= 500
      AND ABS(p.cost_price - ii.unit_price) < 1
    ORDER BY p.id, i.issue_date DESC, i.created_at DESC
  ),
  latest_purch AS (
    SELECT DISTINCT ON (ii.product_id)
      ii.product_id,
      ROUND(public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, 'SAR'), 2) AS purch_base
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE i.type = 'purchase'
      AND i.status <> 'void'
      AND ii.unit_price > 0
    ORDER BY ii.product_id, i.issue_date DESC, i.created_at DESC
  ),
  resolved_cost AS (
    SELECT
      y.id,
      CASE
        WHEN lp.purch_base IS NOT NULL AND lp.purch_base > 0 THEN lp.purch_base
        WHEN y.old_purch > 0 AND y.old_purch < (y.old_cost / 10) THEN ROUND(y.old_purch, 2)
        WHEN y.yer_type = 'purchase' THEN ROUND(y.yer_base_price, 2)
        ELSE ROUND(y.yer_base_price * 0.80, 2)
      END AS new_cost
    FROM yer_cost_match y
    LEFT JOIN latest_purch lp ON lp.product_id = y.id
  )
  UPDATE public.products p
  SET cost_price = rc.new_cost,
      updated_at = now()
  FROM resolved_cost rc
  WHERE p.id = rc.id
    AND rc.new_cost > 0
    AND ABS(p.cost_price - rc.new_cost) >= 0.01;

  GET DIAGNOSTICS v_cost_fixed = ROW_COUNT;

  -- 2) Normalize sale_price where it matches a raw YER invoice unit_price
  WITH yer_sale_match AS (
    SELECT DISTINCT ON (p.id)
      p.id,
      ROUND(public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, 'SAR'), 2) AS yer_base_sale
    FROM public.products p
    JOIN public.invoice_items ii ON ii.product_id = p.id
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE p.deleted_at IS NULL
      AND i.currency_code = 'YER'
      AND i.status <> 'void'
      AND ii.unit_price >= 500
      AND ABS(p.sale_price - ii.unit_price) < 1
    ORDER BY p.id, i.issue_date DESC, i.created_at DESC
  ),
  latest_sale AS (
    SELECT DISTINCT ON (ii.product_id)
      ii.product_id,
      ROUND(public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, 'SAR'), 2) AS latest_base_sale
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE i.type = 'sale'
      AND i.status <> 'void'
      AND ii.unit_price > 0
    ORDER BY ii.product_id, i.issue_date DESC, i.created_at DESC
  )
  UPDATE public.products p
  SET sale_price = COALESCE(NULLIF(ls.latest_base_sale, 0), y.yer_base_sale),
      updated_at = now()
  FROM yer_sale_match y
  LEFT JOIN latest_sale ls ON ls.product_id = y.id
  WHERE p.id = y.id
    AND COALESCE(NULLIF(ls.latest_base_sale, 0), y.yer_base_sale) > 0
    AND ABS(p.sale_price - COALESCE(NULLIF(ls.latest_base_sale, 0), y.yer_base_sale)) >= 0.01;

  GET DIAGNOSTICS v_sale_fixed = ROW_COUNT;

  -- 3) Normalize legacy raw-YER purchase_price column to match SAR cost_price
  UPDATE public.products p
  SET purchase_price = ROUND(p.cost_price, 2),
      updated_at = now()
  WHERE p.deleted_at IS NULL
    AND p.cost_price > 0
    AND p.purchase_price > 1000
    AND (p.purchase_price / p.cost_price) >= 20;

  GET DIAGNOSTICS v_purch_fixed = ROW_COUNT;

  -- 4) Clear/restore legacy raw-YER purchase_price where cost_price = 0 and purchase_price >= 20x SAR sale_price
  WITH latest_purch AS (
    SELECT DISTINCT ON (ii.product_id)
      ii.product_id,
      ROUND(public.fn_to_base_amount(i.currency_code, ii.unit_price, i.exchange_rate, 'SAR'), 2) AS purch_base
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE i.type = 'purchase'
      AND i.status <> 'void'
      AND ii.unit_price > 0
    ORDER BY ii.product_id, i.issue_date DESC, i.created_at DESC
  )
  UPDATE public.products p
  SET purchase_price = COALESCE(lp.purch_base, 0),
      cost_price = COALESCE(NULLIF(p.cost_price, 0), COALESCE(lp.purch_base, 0)),
      updated_at = now()
  FROM (
    SELECT id FROM public.products
    WHERE deleted_at IS NULL
      AND COALESCE(cost_price, 0) <= 0
      AND purchase_price > 1000
      AND sale_price > 0
      AND (purchase_price / sale_price) >= 20
  ) target
  LEFT JOIN latest_purch lp ON lp.product_id = target.id
  WHERE p.id = target.id;

  RAISE NOTICE '[Wave 90] Normalized product prices -> cost_price: %, sale_price: %, purchase_price: %',
    v_cost_fixed, v_sale_fixed, v_purch_fixed;
END $$;
