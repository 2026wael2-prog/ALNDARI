-- ============================================================================
-- Wave 75B: Enable RLS & Company-Scoped Policy on public.product_efa_map
-- Date: 2026-12-06
-- ============================================================================

ALTER TABLE public.product_efa_map ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "product_efa_map_company_access" ON public.product_efa_map;
CREATE POLICY "product_efa_map_company_access"
  ON public.product_efa_map
  FOR ALL
  TO authenticated
  USING (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1
      FROM public.products pr
      JOIN public.user_company_roles ucr ON ucr.company_id = pr.company_id
      WHERE pr.id = product_efa_map.product_id
        AND ucr.user_id = (SELECT auth.uid())
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR EXISTS (
      SELECT 1
      FROM public.products pr
      JOIN public.user_company_roles ucr ON ucr.company_id = pr.company_id
      WHERE pr.id = product_efa_map.product_id
        AND ucr.user_id = (SELECT auth.uid())
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
    )
  );
