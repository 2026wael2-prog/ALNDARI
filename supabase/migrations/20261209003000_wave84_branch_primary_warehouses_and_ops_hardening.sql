-- =============================================================================
-- Wave 84: Multi-Branch Primary Warehouses, Zero-Qty Orphan Cleanup & Admin RPC
-- =============================================================================
-- 1. Multi-branch primary warehouse constraint:
--    The legacy index `uq_one_primary_warehouse_per_company` prevented branches
--    B2 and GN from designating their own primary warehouse. Replace it with a
--    per-(company, branch) unique partial index and mark B2 ('المحل الرئيسي')
--    and GN ('المحل - غمدان') as primary for their respective branches.
-- 2. Zero-quantity orphaned product_stock cleanup:
--    Remove only strictly zero-quantity rows whose product_id no longer exists
--    in `public.products` (zero financial/inventory balance impact).
-- 3. Lightweight `public.get_super_admins_count()` RPC:
--    Eliminates full-table user downloads in AdminHub's `useSuperAdminCount`.
-- =============================================================================

DROP INDEX IF EXISTS public.uq_one_primary_warehouse_per_company;

CREATE UNIQUE INDEX IF NOT EXISTS uq_one_primary_warehouse_per_branch
  ON public.warehouses (
    company_id,
    COALESCE(branch_id, '00000000-0000-0000-0000-000000000000'::uuid)
  )
  WHERE (is_primary = true AND deleted_at IS NULL);

-- Designate primary warehouses for branches B2 & GN where no primary exists yet
UPDATE public.warehouses w
SET is_primary = true
WHERE w.id IN (
  '81340afd-2954-4ff4-9321-4599b0b90833'::uuid, -- B2: المحل الرئيسي
  '883b65aa-34fc-4050-839a-5346ddf66a33'::uuid  -- GN: المحل - غمدان
)
  AND w.deleted_at IS NULL
  AND NOT EXISTS (
    SELECT 1
    FROM public.warehouses existing
    WHERE existing.company_id = w.company_id
      AND existing.branch_id IS NOT DISTINCT FROM w.branch_id
      AND existing.is_primary = true
      AND existing.deleted_at IS NULL
  );

-- Clean strictly zero-quantity orphaned product_stock rows
DELETE FROM public.product_stock ps
WHERE COALESCE(ps.quantity, 0) = 0
  AND NOT EXISTS (
    SELECT 1
    FROM public.products p
    WHERE p.id = ps.product_id
  );

-- Lightweight super-admin count RPC (super-admin only)
CREATE OR REPLACE FUNCTION public.get_super_admins_count()
RETURNS integer
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_count integer;
BEGIN
  IF NOT public.is_super_admin() THEN
    RAISE EXCEPTION 'غير مصرح لك بالوصول إلى إحصائيات المشرفين العامين'
      USING ERRCODE = '42501';
  END IF;

  SELECT COUNT(*)::integer
    INTO v_count
    FROM public.profiles
   WHERE is_super_admin = true;

  RETURN COALESCE(v_count, 0);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_super_admins_count() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_super_admins_count() TO authenticated, service_role;
