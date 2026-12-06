-- ============================================================================
-- Wave 70C: Product Anti-Duplication Guard Trigger (Part Number + Brand & Name)
--           Blocks NEW duplicate products with advisory lock & Arabic 23505 error
--           while preserving existing legacy records and product-merge workflow.
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.fn_guard_product_duplicates()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_norm_name text;
  v_norm_pn text;
  v_norm_brand text;
  v_old_norm_name text := '';
  v_old_norm_pn text := '';
  v_old_norm_brand text := '';
  v_existing_name text;
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF current_setting('app.merging_product', true) = 'true' THEN
    RETURN NEW;
  END IF;

  v_norm_name  := LOWER(REGEXP_REPLACE(TRIM(COALESCE(NEW.name_ar, '')), '\s+', ' ', 'g'));
  v_norm_pn    := LOWER(TRIM(COALESCE(NEW.part_number, '')));
  v_norm_brand := LOWER(TRIM(COALESCE(NEW.brand, '')));

  IF TG_OP = 'UPDATE' THEN
    v_old_norm_name  := LOWER(REGEXP_REPLACE(TRIM(COALESCE(OLD.name_ar, '')), '\s+', ' ', 'g'));
    v_old_norm_pn    := LOWER(TRIM(COALESCE(OLD.part_number, '')));
    v_old_norm_brand := LOWER(TRIM(COALESCE(OLD.brand, '')));
  END IF;

  -- 1. Prevent NEW duplicate (part_number + brand) within the same company
  IF v_norm_pn <> '' AND (TG_OP = 'INSERT' OR v_norm_pn <> v_old_norm_pn OR v_norm_brand <> v_old_norm_brand) THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended('prod_pn:' || NEW.company_id::text || ':' || v_norm_pn || ':' || v_norm_brand, 0)
    );

    SELECT p.name_ar
      INTO v_existing_name
      FROM public.products p
     WHERE p.company_id = NEW.company_id
       AND p.deleted_at IS NULL
       AND p.id IS DISTINCT FROM NEW.id
       AND LOWER(TRIM(COALESCE(p.part_number, ''))) = v_norm_pn
       AND LOWER(TRIM(COALESCE(p.brand, ''))) = v_norm_brand
     LIMIT 1;

    IF v_existing_name IS NOT NULL THEN
      RAISE EXCEPTION 'يوجد صنف مسجل مسبقاً بنفس رقم القطعة (%) والماركة (%): %',
        NEW.part_number, COALESCE(NULLIF(TRIM(NEW.brand), ''), 'بدون ماركة'), v_existing_name
        USING ERRCODE = '23505';
    END IF;
  END IF;

  -- 2. Prevent NEW duplicate normalized Arabic product name within the same company
  IF v_norm_name <> '' AND (TG_OP = 'INSERT' OR v_norm_name <> v_old_norm_name) THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended('prod_name:' || NEW.company_id::text || ':' || v_norm_name, 0)
    );

    SELECT p.name_ar
      INTO v_existing_name
      FROM public.products p
     WHERE p.company_id = NEW.company_id
       AND p.deleted_at IS NULL
       AND p.id IS DISTINCT FROM NEW.id
       AND LOWER(REGEXP_REPLACE(TRIM(COALESCE(p.name_ar, '')), '\s+', ' ', 'g')) = v_norm_name
     LIMIT 1;

    IF v_existing_name IS NOT NULL THEN
      RAISE EXCEPTION 'اسم الصنف (%) مسجل مسبقاً في نفس الشركة. يرجى استخدام الصنف الموجود بدلاً من التكرار',
        NEW.name_ar
        USING ERRCODE = '23505';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_guard_product_duplicates() FROM PUBLIC, anon;

DROP TRIGGER IF EXISTS trg_products_prevent_new_duplicates ON public.products;
CREATE TRIGGER trg_products_prevent_new_duplicates
  BEFORE INSERT OR UPDATE OF name_ar, part_number, brand, deleted_at
  ON public.products
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_guard_product_duplicates();

COMMIT;
