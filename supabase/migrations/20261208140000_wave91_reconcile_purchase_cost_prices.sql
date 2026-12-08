-- =============================================================================
-- Wave 91: Reconcile Purchase Cost Prices in public.products
-- Fixes four evidence-backed purchase-price discrepancies surfaced in the
-- Purchase Invoice Product Explorer:
--   1. cost_price accidentally equal to sale_price when latest purchase invoice
--      proves a lower real SAR cost (1,171+ products confirmed by both columns).
--   2. cost_price > sale_price when latest purchase invoice proves cost <= sale
--      (546 products, e.g., 2740 -> 275, 300 -> 6, 190 -> 30).
--   3. Legacy YER/carton purchase_price >= 100 and > 3x cost_price (27 products).
--   4. Inverted FX cost_price < 0.01 (e.g., 0.0025 = 1/400).
-- =============================================================================

DO $$
DECLARE
  v_eq_sale_fixed   integer := 0;
  v_gt_sale_fixed   integer := 0;
  v_purch_col_fixed integer := 0;
  v_tiny_cost_fixed integer := 0;
BEGIN
  -- 1) Fix products where cost_price = sale_price but latest purchase invoice is lower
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
  SET cost_price = lp.purch_base,
      purchase_price = lp.purch_base,
      updated_at = now()
  FROM latest_purch lp
  WHERE p.id = lp.product_id
    AND p.deleted_at IS NULL
    AND p.cost_price > 0
    AND ABS(p.cost_price - p.sale_price) < 0.01
    AND lp.purch_base > 0
    AND lp.purch_base < p.cost_price
    AND (
      (p.purchase_price > 0 AND ABS(p.purchase_price - lp.purch_base) < 1)
      OR lp.purch_base >= p.cost_price * 0.10
    );

  GET DIAGNOSTICS v_eq_sale_fixed = ROW_COUNT;

  -- 2) Fix products where cost_price > sale_price but latest purchase invoice (or purchase_price) <= sale_price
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
  ),
  candidates AS (
    SELECT
      p.id,
      CASE
        WHEN lp.purch_base IS NOT NULL AND lp.purch_base > 0 AND lp.purch_base <= p.sale_price THEN lp.purch_base
        WHEN p.purchase_price > 0 AND p.purchase_price <= p.sale_price THEN ROUND(p.purchase_price, 2)
        ELSE NULL
      END AS new_cost
    FROM public.products p
    LEFT JOIN latest_purch lp ON lp.product_id = p.id
    WHERE p.deleted_at IS NULL
      AND p.sale_price > 0
      AND p.cost_price > p.sale_price
  )
  UPDATE public.products p
  SET cost_price = c.new_cost,
      purchase_price = c.new_cost,
      updated_at = now()
  FROM candidates c
  WHERE p.id = c.id
    AND c.new_cost IS NOT NULL
    AND c.new_cost > 0;

  GET DIAGNOSTICS v_gt_sale_fixed = ROW_COUNT;

  -- 3) Sync inflated legacy YER/carton purchase_price (>= 100 and > 3x SAR cost_price)
  UPDATE public.products p
  SET purchase_price = ROUND(p.cost_price, 2),
      updated_at = now()
  WHERE p.deleted_at IS NULL
    AND p.cost_price > 0
    AND p.purchase_price >= 100
    AND p.purchase_price > (p.cost_price * 3);

  GET DIAGNOSTICS v_purch_col_fixed = ROW_COUNT;

  -- 4) Fix inverted-FX tiny cost_price (< 0.01, e.g. 0.0025)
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
  SET cost_price = COALESCE(
        NULLIF(lp.purch_base, 0),
        CASE WHEN p.purchase_price >= 1 THEN ROUND(p.purchase_price, 2) ELSE 0 END
      ),
      purchase_price = COALESCE(
        NULLIF(lp.purch_base, 0),
        CASE WHEN p.purchase_price >= 1 THEN ROUND(p.purchase_price, 2) ELSE 0 END
      ),
      updated_at = now()
  FROM (
    SELECT id FROM public.products
    WHERE deleted_at IS NULL
      AND cost_price > 0
      AND cost_price < 0.01
  ) target
  LEFT JOIN latest_purch lp ON lp.product_id = target.id
  WHERE p.id = target.id;

  GET DIAGNOSTICS v_tiny_cost_fixed = ROW_COUNT;

  RAISE NOTICE '[Wave 91] Reconciled purchase costs -> eq_sale: %, gt_sale: %, purch_col: %, tiny_cost: %',
    v_eq_sale_fixed, v_gt_sale_fixed, v_purch_col_fixed, v_tiny_cost_fixed;
END $$;
