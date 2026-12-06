-- ============================================================================
-- Wave 73B (Phase 2): Archive & Clean YER-Poisoned Product Cost Prices
--   - Snapshots all Category A products (cost_price / sale_price BETWEEN 100 AND 1000)
--     into public.product_cost_cleanup_backup_wave73 (RLS enabled) before update.
--   - Converts YER-entered cost_price to SAR using valid purchase_price when available,
--     else ROUND(cost_price / 430.0, 4).
--   - Syncs poisoned product_stock.weighted_avg_cost for the same products.
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.product_cost_cleanup_backup_wave73 (
  product_id uuid PRIMARY KEY,
  company_id uuid NOT NULL,
  sku text,
  name_ar text,
  old_cost_price numeric NOT NULL,
  new_cost_price numeric NOT NULL,
  purchase_price numeric,
  sale_price numeric,
  cleanup_method text NOT NULL,
  cleaned_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.product_cost_cleanup_backup_wave73 ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins can view wave73 cost backup" ON public.product_cost_cleanup_backup_wave73;
CREATE POLICY "Admins can view wave73 cost backup"
  ON public.product_cost_cleanup_backup_wave73
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid())
        AND ucr.company_id = product_cost_cleanup_backup_wave73.company_id
        AND ucr.role IN ('owner', 'admin')
    )
  );

REVOKE ALL ON TABLE public.product_cost_cleanup_backup_wave73 FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.product_cost_cleanup_backup_wave73 TO authenticated;
GRANT ALL ON TABLE public.product_cost_cleanup_backup_wave73 TO service_role;

-- 1. Backup Category A YER-poisoned products (idempotent via ON CONFLICT DO NOTHING)
INSERT INTO public.product_cost_cleanup_backup_wave73 (
  product_id, company_id, sku, name_ar,
  old_cost_price, new_cost_price, purchase_price, sale_price, cleanup_method
)
SELECT
  p.id,
  p.company_id,
  p.sku,
  p.name_ar,
  p.cost_price AS old_cost_price,
  CASE
    WHEN COALESCE(p.purchase_price, 0) > 0 AND p.purchase_price <= p.sale_price * 1.5
      THEN ROUND(p.purchase_price, 4)
    ELSE ROUND(p.cost_price / 430.0, 4)
  END AS new_cost_price,
  p.purchase_price,
  p.sale_price,
  CASE
    WHEN COALESCE(p.purchase_price, 0) > 0 AND p.purchase_price <= p.sale_price * 1.5
      THEN 'valid_sar_purchase_price'
    ELSE 'yer_div_430'
  END AS cleanup_method
FROM public.products p
WHERE p.deleted_at IS NULL
  AND COALESCE(p.item_type, 'product') <> 'service'
  AND COALESCE(p.cost_price, 0) > 0
  AND COALESCE(p.sale_price, 0) > 0
  AND (p.cost_price / p.sale_price) BETWEEN 100 AND 1000
ON CONFLICT (product_id) DO NOTHING;

-- 2. Apply cleaned SAR cost_price to products
UPDATE public.products p
SET cost_price = b.new_cost_price,
    updated_at = now()
FROM public.product_cost_cleanup_backup_wave73 b
WHERE p.id = b.product_id
  AND p.cost_price = b.old_cost_price;

-- 3. Sync poisoned weighted_avg_cost in product_stock for the same products
UPDATE public.product_stock ps
SET weighted_avg_cost = b.new_cost_price,
    updated_at = now()
FROM public.product_cost_cleanup_backup_wave73 b
WHERE ps.product_id = b.product_id
  AND COALESCE(ps.weighted_avg_cost, 0) >= 1500
  AND b.sale_price > 0
  AND (ps.weighted_avg_cost / b.sale_price) >= 100;

COMMIT;
