-- =============================================================================
-- Wave 95: Server-Side Full-Catalog Matcher for Smart Import (43k+ Products)
-- Replaces the 500-row client-side matcher that missed 98.9% of the catalog.
-- Matches every extracted invoice item against ALL active company products via:
--   1. Exact normalized part_number / sku / barcode / product_search_numbers
--   2. Fast pg_trgm trigram Arabic/English fuzzy match on products.name_ar + brand
-- =============================================================================

CREATE OR REPLACE FUNCTION public.match_smart_import_products(
  p_company_id uuid,
  p_items jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_results jsonb := '[]'::jsonb;
  v_item    jsonb;
  v_idx     integer := 0;
  v_name    text;
  v_part    text;
  v_brand   text;
  v_code    text;
  v_cands   jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RETURN '[]'::jsonb;
  END IF;

  -- Lower trigram threshold slightly inside this transaction for Arabic auto-parts names
  PERFORM set_config('pg_trgm.similarity_threshold', '0.25', true);

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_name  := TRIM(COALESCE(v_item->>'name', ''));
    v_part  := TRIM(COALESCE(v_item->>'partNumber', v_item->>'part_number', ''));
    v_brand := LOWER(TRIM(COALESCE(v_item->>'brand', '')));
    v_code  := UPPER(regexp_replace(
      translate(v_part, '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'),
      '[^A-Za-z0-9]', '', 'g'
    ));

    WITH exact_hits AS (
      SELECT DISTINCT ON (p.id)
        p.id,
        p.name_ar AS name,
        COALESCE(p.sku, '') AS sku,
        COALESCE(p.part_number, '') AS part_number,
        COALESCE(p.brand, '') AS brand,
        COALESCE(NULLIF(p.cost_price, 0), p.purchase_price, 0)::numeric AS cost_price,
        COALESCE(p.sale_price, 0)::numeric AS selling_price,
        CASE
          WHEN v_brand <> '' AND LOWER(COALESCE(p.brand, '')) LIKE '%' || v_brand || '%' THEN 1.00::numeric
          WHEN UPPER(regexp_replace(COALESCE(p.part_number, ''), '[^A-Za-z0-9]', '', 'g')) = v_code THEN 0.96::numeric
          WHEN UPPER(regexp_replace(COALESCE(p.sku, ''), '[^A-Za-z0-9]', '', 'g')) = v_code THEN 0.95::numeric
          ELSE 0.92::numeric
        END AS score,
        CASE
          WHEN v_brand <> '' AND LOWER(COALESCE(p.brand, '')) LIKE '%' || v_brand || '%' THEN 'exact_part_brand'
          WHEN UPPER(regexp_replace(COALESCE(p.part_number, ''), '[^A-Za-z0-9]', '', 'g')) = v_code THEN 'exact_part'
          WHEN UPPER(regexp_replace(COALESCE(p.sku, ''), '[^A-Za-z0-9]', '', 'g')) = v_code THEN 'exact_sku'
          ELSE 'exact_alt'
        END AS reason
      FROM public.product_search_numbers psn
      JOIN public.products p ON p.id = psn.product_id
      WHERE LENGTH(v_code) >= 3
        AND psn.company_id = p_company_id
        AND psn.normalized_number = v_code
        AND p.company_id = p_company_id
        AND p.deleted_at IS NULL
      ORDER BY p.id, score DESC
      LIMIT 5
    ),
    fuzzy_hits AS (
      SELECT
        p.id,
        p.name_ar AS name,
        COALESCE(p.sku, '') AS sku,
        COALESCE(p.part_number, '') AS part_number,
        COALESCE(p.brand, '') AS brand,
        COALESCE(NULLIF(p.cost_price, 0), p.purchase_price, 0)::numeric AS cost_price,
        COALESCE(p.sale_price, 0)::numeric AS selling_price,
        LEAST(
          0.92,
          ROUND(
            (
              similarity(p.name_ar, v_name)
              + CASE
                  WHEN v_brand <> '' AND LOWER(COALESCE(p.brand, '')) LIKE '%' || v_brand || '%' THEN 0.12
                  ELSE 0
                END
            )::numeric,
            2
          )
        ) AS score,
        'fuzzy_name'::text AS reason
      FROM public.products p
      WHERE LENGTH(v_name) >= 3
        AND p.company_id = p_company_id
        AND p.deleted_at IS NULL
        AND p.name_ar % v_name
        AND NOT EXISTS (SELECT 1 FROM exact_hits eh WHERE eh.id = p.id)
      ORDER BY similarity(p.name_ar, v_name) DESC
      LIMIT 5
    ),
    combined AS (
      SELECT * FROM exact_hits
      UNION ALL
      SELECT * FROM fuzzy_hits
    ),
    top3 AS (
      SELECT *
      FROM combined
      WHERE score >= 0.32
      ORDER BY score DESC
      LIMIT 3
    )
    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'id', t.id,
          'name', t.name,
          'sku', t.sku,
          'partNumber', t.part_number,
          'brand', t.brand,
          'costPrice', t.cost_price,
          'sellingPrice', t.selling_price,
          'score', t.score,
          'reason', t.reason
        )
        ORDER BY t.score DESC
      ),
      '[]'::jsonb
    )
    INTO v_cands
    FROM top3 t;

    v_results := v_results || jsonb_build_array(
      jsonb_build_object(
        'itemIndex', v_idx,
        'candidates', v_cands
      )
    );
    v_idx := v_idx + 1;
  END LOOP;

  RETURN v_results;
END;
$function$;

REVOKE ALL ON FUNCTION public.match_smart_import_products(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.match_smart_import_products(uuid, jsonb) TO authenticated;
