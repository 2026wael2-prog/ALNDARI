-- ============================================================================
-- Wave 52: VIN Intelligence Strict-Priority Matching & Zero-Duplication Engine
-- ============================================================================
-- Strict matching priority (per business rule):
--   1. Part Number (products.part_number + product_search_numbers PRIMARY)
--   2. Alternative Number (products.alternative_numbers + product_search_numbers ALTERNATIVE/CROSS_REF)
--   3. Product Name (products.name_ar)
--   * SKU (products.sku / product_search_numbers SKU) is STRICTLY EXCLUDED
--     from all matching logic.
--
-- Components:
--   1. public.normalize_ar_text(text) — Arabic text normalizer
--   2. public.resolve_vehicle_aliases(text, text) — Bilingual (AR/EN) vehicle aliases
--   3. public.find_existing_inventory_product(uuid, text, text, jsonb) — Shared strict-priority deduplicator
--   4. public.match_vin_parts_against_inventory(uuid, jsonb) — Batch pre-save duplicate preview RPC
--   5. public.get_matching_inventory_products(uuid, text, text, integer) — Bilingual + multi-tier vehicle matching
--   6. public.add_vin_parts_to_inventory(uuid, jsonb, jsonb) — Strict zero-duplication insert-or-link RPC
-- ============================================================================

-- 1. Arabic text normalizer (unifies alef/taa marbuta/yaa, strips diacritics & extra spaces)
CREATE OR REPLACE FUNCTION public.normalize_ar_text(input_text text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $$
    SELECT trim(
        regexp_replace(
            translate(
                regexp_replace(lower(COALESCE(input_text, '')), '[\u064B-\u065F\u0670\u0640]', '', 'g'),
                'أإآةى',
                'اااهي'
            ),
            '\s+',
            ' ',
            'g'
        )
    );
$$;

-- 2. Bilingual (Arabic / English / Gulf-Yemeni variants) make & model alias resolver
CREATE OR REPLACE FUNCTION public.resolve_vehicle_aliases(
    p_make text,
    p_model text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO 'public'
AS $$
DECLARE
    v_make_norm   text;
    v_model_norm  text;
    v_make_list   text[] := ARRAY[]::text[];
    v_model_list  text[] := ARRAY[]::text[];
BEGIN
    v_make_norm  := public.normalize_ar_text(p_make);
    v_model_norm := public.normalize_ar_text(p_model);

    IF v_make_norm <> '' THEN
        v_make_list := array_append(v_make_list, v_make_norm);
        v_make_list := CASE
            WHEN v_make_norm IN ('toyota', 'تويوتا', 'تايوتا')
                THEN ARRAY['toyota', 'تويوتا', 'تايوتا']
            WHEN v_make_norm IN ('nissan', 'نيسان', 'نسان')
                THEN ARRAY['nissan', 'نيسان', 'نسان']
            WHEN v_make_norm IN ('hyundai', 'هيونداي', 'هونداي', 'هايونداي')
                THEN ARRAY['hyundai', 'هيونداي', 'هونداي', 'هايونداي']
            WHEN v_make_norm IN ('kia', 'كيا')
                THEN ARRAY['kia', 'كيا']
            WHEN v_make_norm IN ('honda', 'هوندا')
                THEN ARRAY['honda', 'هوندا']
            WHEN v_make_norm IN ('lexus', 'لكزس', 'لكسز')
                THEN ARRAY['lexus', 'لكزس', 'لكسز']
            WHEN v_make_norm IN ('mitsubishi', 'ميتسوبيشي', 'متسوبيشي', 'ميتسوبيشى')
                THEN ARRAY['mitsubishi', 'ميتسوبيشي', 'متسوبيشي']
            WHEN v_make_norm IN ('isuzu', 'ايسوزو', 'ايسوز', 'سوزو')
                THEN ARRAY['isuzu', 'ايسوزو', 'إيسوزو']
            WHEN v_make_norm IN ('suzuki', 'سوزوكي', 'سزوكي')
                THEN ARRAY['suzuki', 'سوزوكي', 'سزوكي']
            WHEN v_make_norm IN ('mazda', 'مازدا')
                THEN ARRAY['mazda', 'مازدا']
            WHEN v_make_norm IN ('ford', 'فورد', 'فرد')
                THEN ARRAY['ford', 'فورد', 'فرد']
            WHEN v_make_norm IN ('chevrolet', 'chevy', 'شفروليه', 'شيفروليه', 'شفر')
                THEN ARRAY['chevrolet', 'chevy', 'شفروليه', 'شيفروليه', 'شفر']
            WHEN v_make_norm IN ('gmc', 'جمس')
                THEN ARRAY['gmc', 'جمس']
            WHEN v_make_norm IN ('mercedes', 'mercedes-benz', 'مرسيدس')
                THEN ARRAY['mercedes', 'mercedes-benz', 'مرسيدس']
            WHEN v_make_norm IN ('bmw', 'بي ام دبليو', 'بي ام')
                THEN ARRAY['bmw', 'بي ام دبليو', 'بي ام']
            ELSE v_make_list
        END;
    END IF;

    IF v_model_norm <> '' THEN
        v_model_list := array_append(v_model_list, v_model_norm);
        v_model_list := CASE
            WHEN v_model_norm IN ('yaris', 'يارس', 'ياريس')
                THEN ARRAY['yaris', 'يارس', 'ياريس']
            WHEN v_model_norm IN ('corolla', 'كورولا', 'كرولا', 'كورلا')
                THEN ARRAY['corolla', 'كورولا', 'كرولا', 'كورلا']
            WHEN v_model_norm IN ('camry', 'كامري', 'كامرى')
                THEN ARRAY['camry', 'كامري']
            WHEN v_model_norm IN ('hilux', 'هايلكس', 'هيلكس', 'هايلوكس', 'هيلوكس')
                THEN ARRAY['hilux', 'هايلكس', 'هيلكس', 'هايلوكس', 'هيلوكس']
            WHEN v_model_norm IN ('land cruiser', 'landcruiser', 'لاندكروزر', 'لاند كروزر', 'شاص', 'ربع', 'صالون')
                THEN ARRAY['land cruiser', 'landcruiser', 'لاندكروزر', 'لاند كروزر', 'شاص', 'ربع', 'صالون']
            WHEN v_model_norm IN ('prado', 'برادو')
                THEN ARRAY['prado', 'برادو']
            WHEN v_model_norm IN ('fortuner', 'فورتشنر', 'فورتنر')
                THEN ARRAY['fortuner', 'فورتشنر', 'فورتنر']
            WHEN v_model_norm IN ('hiace', 'هايس', 'باص')
                THEN ARRAY['hiace', 'هايس']
            WHEN v_model_norm IN ('rav4', 'rav 4', 'راف فور', 'راف 4', 'راف4')
                THEN ARRAY['rav4', 'rav 4', 'راف فور', 'راف 4', 'راف4']
            WHEN v_model_norm IN ('avalon', 'افالون')
                THEN ARRAY['avalon', 'افالون', 'أفالون']
            WHEN v_model_norm IN ('innova', 'انوفا')
                THEN ARRAY['innova', 'انوفا', 'إنوفا']
            WHEN v_model_norm IN ('rush', 'راش')
                THEN ARRAY['rush', 'راش']
            WHEN v_model_norm IN ('sunny', 'صني', 'سني')
                THEN ARRAY['sunny', 'صني', 'سني']
            WHEN v_model_norm IN ('patrol', 'باترول', 'بترول')
                THEN ARRAY['patrol', 'باترول', 'بترول']
            WHEN v_model_norm IN ('altima', 'التيما')
                THEN ARRAY['altima', 'التيما', 'ألتيما']
            WHEN v_model_norm IN ('navara', 'نافارا', 'نفارا')
                THEN ARRAY['navara', 'نافارا', 'نفارا']
            WHEN v_model_norm IN ('datsun', 'ددسن', 'داتسون')
                THEN ARRAY['datsun', 'ددسن', 'داتسون']
            WHEN v_model_norm IN ('elantra', 'النترا', 'الانترا')
                THEN ARRAY['elantra', 'النترا', 'إلنترا', 'الانترا']
            WHEN v_model_norm IN ('sonata', 'سوناتا', 'سناتا')
                THEN ARRAY['sonata', 'سوناتا', 'سناتا']
            WHEN v_model_norm IN ('accent', 'اكسنت')
                THEN ARRAY['accent', 'اكسنت', 'أكسنت']
            WHEN v_model_norm IN ('tucson', 'توسان')
                THEN ARRAY['tucson', 'توسان']
            WHEN v_model_norm IN ('santa fe', 'santafe', 'سنتافي', 'سانتافي', 'سنتافيه')
                THEN ARRAY['santa fe', 'santafe', 'سنتافي', 'سانتافي', 'سنتافيه']
            WHEN v_model_norm IN ('cerato', 'سيراتو')
                THEN ARRAY['cerato', 'سيراتو']
            WHEN v_model_norm IN ('optima', 'اوبتيما')
                THEN ARRAY['optima', 'اوبتيما', 'أوبتيما']
            WHEN v_model_norm IN ('sportage', 'سبورتاج')
                THEN ARRAY['sportage', 'سبورتاج']
            WHEN v_model_norm IN ('rio', 'ريو')
                THEN ARRAY['rio', 'ريو']
            WHEN v_model_norm IN ('accord', 'اكورد')
                THEN ARRAY['accord', 'اكورد', 'أكورد']
            WHEN v_model_norm IN ('civic', 'سيفيك', 'سيفك')
                THEN ARRAY['civic', 'سيفيك', 'سيفك']
            WHEN v_model_norm IN ('pajero', 'باجيرو')
                THEN ARRAY['pajero', 'باجيرو']
            WHEN v_model_norm IN ('lancer', 'لانسر')
                THEN ARRAY['lancer', 'لانسر']
            WHEN v_model_norm IN ('canter', 'كانتر', 'دينا')
                THEN ARRAY['canter', 'كانتر', 'دينا']
            WHEN v_model_norm IN ('d-max', 'dmax', 'ديماكس', 'ديمكس')
                THEN ARRAY['d-max', 'dmax', 'ديماكس', 'ديمكس']
            ELSE v_model_list
        END;
    END IF;

    RETURN jsonb_build_object(
        'make_aliases',  to_jsonb(v_make_list),
        'model_aliases', to_jsonb(v_model_list)
    );
END;
$$;

-- 3. Shared strict-priority single-part lookup (NO SKU MATCHING)
-- Priority 1: part_number (exact / normalized / product_search_numbers PRIMARY)
-- Priority 2: alternative_numbers / product_search_numbers (ALTERNATIVE, CROSS_REF)
-- Priority 3: name_ar (embedded part number >= 5 chars, or exact normalized Arabic name)
CREATE OR REPLACE FUNCTION public.find_existing_inventory_product(
    p_company_id uuid,
    p_part_number text DEFAULT NULL::text,
    p_description text DEFAULT NULL::text,
    p_alt_numbers jsonb DEFAULT NULL::jsonb
)
RETURNS TABLE(
    product_id uuid,
    match_tier text
)
LANGUAGE plpgsql
STABLE
SET search_path TO 'public'
AS $$
DECLARE
    v_part_no       text;
    v_norm_part_no  text;
    v_desc_norm     text;
    v_alt_norms     text[] := ARRAY[]::text[];
    v_found_id      uuid;
BEGIN
    v_part_no      := NULLIF(TRIM(COALESCE(p_part_number, '')), '');
    v_norm_part_no := CASE WHEN v_part_no IS NOT NULL THEN public.normalize_oem_v1(v_part_no) ELSE '' END;
    v_desc_norm    := public.normalize_ar_text(p_description);

    IF p_alt_numbers IS NOT NULL AND jsonb_typeof(p_alt_numbers) = 'array' THEN
        SELECT COALESCE(array_agg(DISTINCT norm_val), ARRAY[]::text[])
        INTO v_alt_norms
        FROM (
            SELECT public.normalize_oem_v1(val) AS norm_val
            FROM jsonb_array_elements_text(p_alt_numbers) AS val
        ) t
        WHERE norm_val <> '';
    END IF;

    -- ── Priority 1: Primary Part Number (NO SKU) ─────────────────────────────
    IF v_part_no IS NOT NULL THEN
        SELECT p.id INTO v_found_id
        FROM public.products p
        WHERE p.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND (
              (p.part_number IS NOT NULL AND lower(TRIM(p.part_number)) = lower(v_part_no))
              OR (v_norm_part_no <> '' AND p.part_number IS NOT NULL AND public.normalize_oem_v1(p.part_number) = v_norm_part_no)
              OR (
                  v_norm_part_no <> ''
                  AND EXISTS (
                      SELECT 1
                      FROM public.product_search_numbers psn
                      WHERE psn.company_id = p_company_id
                        AND psn.product_id = p.id
                        AND psn.number_type = 'PRIMARY'
                        AND psn.normalized_number = v_norm_part_no
                  )
              )
          )
        ORDER BY p.created_at ASC
        LIMIT 1;

        IF v_found_id IS NOT NULL THEN
            RETURN QUERY SELECT v_found_id, 'part_number'::text;
            RETURN;
        END IF;
    END IF;

    -- ── Priority 2: Alternative / Cross-Ref Number (STRICTLY EXCLUDING SKU) ──
    IF v_part_no IS NOT NULL OR array_length(v_alt_norms, 1) > 0 THEN
        SELECT p.id INTO v_found_id
        FROM public.products p
        WHERE p.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND (
              (
                  v_norm_part_no <> ''
                  AND EXISTS (
                      SELECT 1
                      FROM public.product_search_numbers psn
                      WHERE psn.company_id = p_company_id
                        AND psn.product_id = p.id
                        AND psn.number_type IN ('ALTERNATIVE', 'CROSS_REF')
                        AND psn.normalized_number = v_norm_part_no
                  )
              )
              OR (
                  v_part_no IS NOT NULL
                  AND length(v_part_no) >= 4
                  AND p.alternative_numbers IS NOT NULL
                  AND p.alternative_numbers ILIKE '%' || v_part_no || '%'
              )
              OR (
                  array_length(v_alt_norms, 1) > 0
                  AND EXISTS (
                      SELECT 1
                      FROM public.product_search_numbers psn
                      WHERE psn.company_id = p_company_id
                        AND psn.product_id = p.id
                        AND psn.number_type IN ('PRIMARY', 'ALTERNATIVE', 'CROSS_REF')
                        AND psn.normalized_number = ANY(v_alt_norms)
                  )
              )
          )
        ORDER BY p.created_at ASC
        LIMIT 1;

        IF v_found_id IS NOT NULL THEN
            RETURN QUERY SELECT v_found_id, 'alternative_number'::text;
            RETURN;
        END IF;
    END IF;

    -- ── Priority 3: Product Name (embedded OEM number or exact normalized name)
    IF (v_part_no IS NOT NULL AND length(v_part_no) >= 5) OR length(v_desc_norm) >= 4 THEN
        SELECT p.id INTO v_found_id
        FROM public.products p
        WHERE p.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND (
              (v_part_no IS NOT NULL AND length(v_part_no) >= 5 AND p.name_ar ILIKE '%' || v_part_no || '%')
              OR (length(v_desc_norm) >= 4 AND public.normalize_ar_text(p.name_ar) = v_desc_norm)
          )
        ORDER BY
            CASE WHEN v_part_no IS NOT NULL AND length(v_part_no) >= 5 AND p.name_ar ILIKE '%' || v_part_no || '%' THEN 1 ELSE 2 END,
            p.created_at ASC
        LIMIT 1;

        IF v_found_id IS NOT NULL THEN
            RETURN QUERY SELECT v_found_id, 'product_name'::text;
            RETURN;
        END IF;
    END IF;

    RETURN;
END;
$$;

-- 4. Batch pre-save duplicate preview RPC for PartsExtractTab
CREATE OR REPLACE FUNCTION public.match_vin_parts_against_inventory(
    p_company_id uuid,
    p_parts jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_company uuid;
    v_part    jsonb;
    v_match   record;
    v_prod    record;
    v_results jsonb := '[]'::jsonb;
BEGIN
    v_company := public.verify_company_access(p_company_id);

    FOR v_part IN SELECT value FROM jsonb_array_elements(COALESCE(p_parts, '[]'::jsonb)) LOOP
        SELECT m.product_id, m.match_tier
        INTO v_match
        FROM public.find_existing_inventory_product(
            v_company,
            NULLIF(TRIM(COALESCE(v_part->>'part_number', '')), ''),
            NULLIF(TRIM(COALESCE(v_part->>'description', '')), ''),
            CASE WHEN jsonb_typeof(v_part->'alt_numbers') = 'array' THEN v_part->'alt_numbers' ELSE NULL END
        ) m
        LIMIT 1;

        IF v_match.product_id IS NOT NULL THEN
            SELECT
                p.id,
                p.name_ar,
                p.part_number,
                p.brand,
                p.sale_price,
                COALESCE((SELECT SUM(ps.quantity) FROM public.product_stock ps WHERE ps.product_id = p.id), 0) AS quantity
            INTO v_prod
            FROM public.products p
            WHERE p.id = v_match.product_id;

            v_results := v_results || jsonb_build_object(
                'client_id',   COALESCE(v_part->>'client_id', ''),
                'product_id',  v_prod.id,
                'name_ar',     v_prod.name_ar,
                'part_number', v_prod.part_number,
                'brand',       v_prod.brand,
                'sale_price',  COALESCE(v_prod.sale_price, 0),
                'quantity',    COALESCE(v_prod.quantity, 0),
                'match_tier',  v_match.match_tier
            );
        END IF;
    END LOOP;

    RETURN v_results;
END;
$$;

REVOKE ALL ON FUNCTION public.match_vin_parts_against_inventory(uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.match_vin_parts_against_inventory(uuid, jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.match_vin_parts_against_inventory(uuid, jsonb) TO authenticated;

-- 5. get_matching_inventory_products (Bilingual + Strict Priority: Part# -> Alt# -> Product Name, NO SKU)
CREATE OR REPLACE FUNCTION public.get_matching_inventory_products(
    p_company_id uuid,
    p_vehicle_make text,
    p_vehicle_model text DEFAULT NULL::text,
    p_year integer DEFAULT NULL::integer
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_company       uuid;
    v_aliases       jsonb;
    v_make_aliases  text[];
    v_model_aliases text[];
    v_name_terms    text[];
    v_year_text     text;
    v_result        jsonb;
BEGIN
    v_company := public.verify_company_access(p_company_id);

    v_aliases := public.resolve_vehicle_aliases(p_vehicle_make, p_vehicle_model);
    SELECT COALESCE(array_agg(x), ARRAY[]::text[]) INTO v_make_aliases
    FROM jsonb_array_elements_text(v_aliases->'make_aliases') x;
    SELECT COALESCE(array_agg(x), ARRAY[]::text[]) INTO v_model_aliases
    FROM jsonb_array_elements_text(v_aliases->'model_aliases') x;

    v_name_terms := CASE
        WHEN array_length(v_model_aliases, 1) > 0 THEN v_model_aliases
        ELSE v_make_aliases
    END;
    v_year_text := CASE WHEN p_year IS NOT NULL THEN p_year::text ELSE NULL END;

    WITH all_candidates AS (
        -- Tier 1A: Direct vehicle_products / product_fitment links for matching bilingual vehicle
        SELECT
            p.id                                  AS product_id,
            p.sku,
            p.part_number,
            p.name_ar,
            p.brand,
            p.sale_price,
            p.status,
            vp.fitment_status                     AS compatibility_status,
            'vehicle_link'::text                  AS match_source,
            CASE vp.fitment_status
                WHEN 'CONFIRMED' THEN 1
                WHEN 'POSSIBLE'  THEN 2
                ELSE 3
            END                                   AS compat_rank,
            1                                     AS year_boost
        FROM public.vehicles v
        JOIN public.vehicle_products vp
            ON vp.vehicle_id = v.id
            AND vp.company_id = v_company
        JOIN public.products p
            ON p.id = vp.product_id
            AND p.company_id = v_company
            AND p.deleted_at IS NULL
        WHERE v.deleted_at IS NULL
          AND public.normalize_ar_text(v.make) = ANY(v_make_aliases)
          AND (
              array_length(v_model_aliases, 1) IS NULL
              OR public.normalize_ar_text(v.model) = ANY(v_model_aliases)
          )
          AND (
              p_year IS NULL
              OR v.year_start = 0
              OR (v.year_start <= p_year AND v.year_end >= p_year)
          )

        UNION ALL

        -- Tier 1B: part_compatibility matched by Primary Part Number (NO SKU)
        SELECT
            p.id                                  AS product_id,
            p.sku,
            p.part_number,
            p.name_ar,
            p.brand,
            p.sale_price,
            p.status,
            pc.compatibility_status,
            'part_number_match'::text             AS match_source,
            CASE pc.compatibility_status
                WHEN 'CONFIRMED'      THEN 1
                WHEN 'POSSIBLE'       THEN 2
                WHEN 'UNKNOWN'        THEN 3
                WHEN 'NOT_COMPATIBLE' THEN 5
                ELSE 4
            END                                   AS compat_rank,
            1                                     AS year_boost
        FROM public.part_compatibility pc
        JOIN public.products p
            ON p.company_id = v_company
            AND p.deleted_at IS NULL
            AND p.part_number IS NOT NULL
            AND (
                lower(TRIM(p.part_number)) = lower(TRIM(pc.part_number))
                OR (
                    public.normalize_oem_v1(p.part_number) <> ''
                    AND public.normalize_oem_v1(p.part_number) = public.normalize_oem_v1(pc.part_number)
                )
            )
        WHERE pc.company_id = v_company
          AND public.normalize_ar_text(pc.vehicle_make) = ANY(v_make_aliases)
          AND (
              array_length(v_model_aliases, 1) IS NULL
              OR pc.vehicle_model IS NULL
              OR public.normalize_ar_text(pc.vehicle_model) = ANY(v_model_aliases)
          )
          AND (
              p_year IS NULL
              OR pc.vehicle_year_from IS NULL
              OR (pc.vehicle_year_from <= p_year
                  AND (pc.vehicle_year_to IS NULL OR pc.vehicle_year_to >= p_year))
          )

        UNION ALL

        -- Tier 2: part_compatibility matched by Alternative / Cross-Ref Number (NO SKU)
        SELECT
            p.id                                  AS product_id,
            p.sku,
            p.part_number,
            p.name_ar,
            p.brand,
            p.sale_price,
            p.status,
            pc.compatibility_status,
            'alternative_match'::text             AS match_source,
            CASE pc.compatibility_status
                WHEN 'CONFIRMED'      THEN 2
                WHEN 'POSSIBLE'       THEN 3
                WHEN 'UNKNOWN'        THEN 4
                ELSE 5
            END                                   AS compat_rank,
            1                                     AS year_boost
        FROM public.part_compatibility pc
        JOIN public.product_search_numbers psn
            ON psn.company_id = v_company
            AND psn.number_type IN ('ALTERNATIVE', 'CROSS_REF')
            AND psn.normalized_number = public.normalize_oem_v1(pc.part_number)
        JOIN public.products p
            ON p.id = psn.product_id
            AND p.company_id = v_company
            AND p.deleted_at IS NULL
        WHERE pc.company_id = v_company
          AND public.normalize_oem_v1(pc.part_number) <> ''
          AND public.normalize_ar_text(pc.vehicle_make) = ANY(v_make_aliases)
          AND (
              array_length(v_model_aliases, 1) IS NULL
              OR pc.vehicle_model IS NULL
              OR public.normalize_ar_text(pc.vehicle_model) = ANY(v_model_aliases)
          )
          AND (
              p_year IS NULL
              OR pc.vehicle_year_from IS NULL
              OR (pc.vehicle_year_from <= p_year
                  AND (pc.vehicle_year_to IS NULL OR pc.vehicle_year_to >= p_year))
          )

        UNION ALL

        -- Tier 3: Product Name (name_ar) matching bilingual model/make aliases (NO SKU)
        SELECT
            sub.product_id,
            sub.sku,
            sub.part_number,
            sub.name_ar,
            sub.brand,
            sub.sale_price,
            sub.status,
            'POSSIBLE'::text                      AS compatibility_status,
            'name_match'::text                    AS match_source,
            4                                     AS compat_rank,
            sub.year_boost
        FROM (
            SELECT
                p.id                              AS product_id,
                p.sku,
                p.part_number,
                p.name_ar,
                p.brand,
                p.sale_price,
                p.status,
                CASE
                    WHEN v_year_text IS NOT NULL AND p.name_ar LIKE '%' || v_year_text || '%' THEN 1
                    ELSE 0
                END                               AS year_boost
            FROM public.products p
            WHERE p.company_id = v_company
              AND p.deleted_at IS NULL
              AND p.status = 'active'
              AND array_length(v_name_terms, 1) > 0
              AND EXISTS (
                  SELECT 1
                  FROM unnest(v_name_terms) AS term
                  WHERE length(term) >= 2
                    AND p.name_ar ILIKE '%' || term || '%'
              )
            ORDER BY
                CASE WHEN v_year_text IS NOT NULL AND p.name_ar LIKE '%' || v_year_text || '%' THEN 0 ELSE 1 END,
                p.created_at DESC
            LIMIT 150
        ) sub
    ),
    deduped AS (
        SELECT DISTINCT ON (c.product_id)
            c.product_id,
            c.sku,
            c.part_number,
            c.name_ar,
            c.brand,
            c.sale_price,
            COALESCE(
                (SELECT SUM(ps.quantity) FROM public.product_stock ps WHERE ps.product_id = c.product_id),
                0
            )                                     AS quantity,
            c.status,
            c.compatibility_status,
            c.match_source,
            c.compat_rank,
            c.year_boost
        FROM all_candidates c
        ORDER BY c.product_id, c.compat_rank ASC, c.year_boost DESC
    )
    SELECT jsonb_agg(
        row_to_json(d)
        ORDER BY d.compat_rank ASC, d.year_boost DESC, (d.quantity > 0) DESC, d.name_ar ASC
    )
    INTO v_result
    FROM deduped d;

    RETURN COALESCE(v_result, '[]'::jsonb);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_matching_inventory_products(uuid, text, text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_matching_inventory_products(uuid, text, text, integer) FROM anon;
GRANT EXECUTE ON FUNCTION public.get_matching_inventory_products(uuid, text, text, integer) TO authenticated;

-- 6. add_vin_parts_to_inventory (Strict Zero-Duplication: Part# -> Alt# -> Name, NO SKU)
CREATE OR REPLACE FUNCTION public.add_vin_parts_to_inventory(
    p_company_id uuid,
    p_vehicle jsonb,
    p_parts jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_company        uuid;
    v_vehicle_id     uuid;
    v_make           text;
    v_model          text;
    v_year           integer;
    v_year_from      integer;
    v_year_to        integer;
    v_part           jsonb;
    v_base           text;
    v_sku            text;
    v_suffix         text;
    v_product_id     uuid;
    v_match_tier     text;
    v_source         text;
    v_part_no        text;
    v_description    text;
    v_purchase_price numeric;
    v_sale_price     numeric;
    v_added          integer := 0;
    v_existing       integer := 0;
BEGIN
    v_company := public.verify_company_access(p_company_id);
    IF NOT public.user_is_admin_or_manager(p_company_id) THEN
        RAISE EXCEPTION 'Insufficient privileges to add products' USING ERRCODE = '42501';
    END IF;

    v_make := COALESCE(NULLIF(TRIM(p_vehicle->>'make'), ''), '');
    IF v_make = '' THEN
        RAISE EXCEPTION 'Vehicle make is required' USING ERRCODE = '22023';
    END IF;
    v_model     := NULLIF(TRIM(p_vehicle->>'model'), '');
    v_year      := NULLIF(p_vehicle->>'year', '')::integer;
    v_year_from := COALESCE(NULLIF(p_vehicle->>'year_start', '')::integer, v_year);
    v_year_to   := COALESCE(NULLIF(p_vehicle->>'year_end', '')::integer, v_year);

    v_vehicle_id := NULLIF(p_vehicle->>'id', '')::uuid;
    IF v_vehicle_id IS NULL THEN
        v_vehicle_id := public.ensure_vehicle(
            v_make, v_model, v_year,
            NULLIF(p_vehicle->>'engine', ''), NULLIF(p_vehicle->>'body_type', ''),
            NULLIF(p_vehicle->>'drive_type', ''), NULLIF(p_vehicle->>'fuel_type', ''),
            NULLIF(p_vehicle->>'transmission', ''), NULLIF(p_vehicle->>'region', '')
        );
    END IF;

    FOR v_part IN SELECT value FROM jsonb_array_elements(COALESCE(p_parts, '[]'::jsonb)) LOOP
        v_part_no        := NULLIF(TRIM(COALESCE(v_part->>'part_number', '')), '');
        v_description    := NULLIF(TRIM(COALESCE(v_part->>'description', '')), '');
        v_purchase_price := COALESCE(NULLIF(v_part->>'purchase_price', '')::numeric, 0);
        v_sale_price     := COALESCE(NULLIF(v_part->>'sale_price', '')::numeric, 0);

        v_product_id := NULL;
        v_match_tier := NULL;

        -- Strict priority dedup check (1. part_number -> 2. alternative_number -> 3. product_name; NO SKU)
        SELECT m.product_id, m.match_tier
        INTO v_product_id, v_match_tier
        FROM public.find_existing_inventory_product(
            v_company,
            v_part_no,
            v_description,
            CASE WHEN jsonb_typeof(v_part->'alt_numbers') = 'array' THEN v_part->'alt_numbers' ELSE NULL END
        ) m
        LIMIT 1;

        IF v_product_id IS NOT NULL THEN
            v_existing := v_existing + 1;
        ELSE
            v_base   := left(upper(regexp_replace(COALESCE(v_part_no, ''), '[^A-Z0-9]', '', 'g')), 24);
            v_suffix := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
            v_sku := CASE WHEN v_base <> '' THEN 'VIN-' || v_base || '-' || v_suffix ELSE 'VIN-' || v_suffix END;

            INSERT INTO public.products (
                company_id, name_ar, sku, part_number, brand,
                sale_price, purchase_price, cost_price, min_stock_level, unit, status
            ) VALUES (
                v_company,
                COALESCE(v_description, v_part_no, 'قطعة غيار'),
                v_sku,
                v_part_no,
                COALESCE(NULLIF(v_part->>'manufacturer', ''), v_make),
                v_sale_price,
                v_purchase_price,
                v_purchase_price,
                0, 'pcs', 'active'
            )
            RETURNING id INTO v_product_id;

            v_added := v_added + 1;
        END IF;

        -- Link product (existing or newly added) to vehicle without duplicating
        INSERT INTO public.vehicle_products (
            company_id, vehicle_id, product_id, fitment_status, source, created_by
        ) VALUES (
            v_company, v_vehicle_id, v_product_id, 'POSSIBLE', 'vin_extract', auth.uid()
        )
        ON CONFLICT (vehicle_id, product_id) DO NOTHING;

        INSERT INTO public.product_fitment (
            company_id, product_id, vehicle_id, notes
        ) VALUES (
            v_company, v_product_id, v_vehicle_id, 'vin_extract'
        )
        ON CONFLICT (product_id, vehicle_id) DO NOTHING;

        v_source := CASE upper(COALESCE(v_part->>'source', 'manual'))
            WHEN 'MEGAZIP' THEN 'MEGAZIP'
            WHEN 'AI' THEN 'AI'
            WHEN 'FAPI' THEN 'FAPI'
            ELSE 'MANUAL'
        END;

        IF v_part_no IS NOT NULL THEN
            INSERT INTO public.part_compatibility (
                company_id, part_number, manufacturer,
                vehicle_make, vehicle_model, vehicle_year_from, vehicle_year_to,
                compatibility_status, source, confidence, evidence
            ) VALUES (
                v_company,
                v_part_no,
                NULLIF(v_part->>'manufacturer', ''),
                v_make, v_model, v_year_from, v_year_to,
                'POSSIBLE', v_source, 2,
                jsonb_build_object(
                    'method', 'add_vin_parts_to_inventory',
                    'dedup_tier', COALESCE(v_match_tier, 'new_product')
                )
            )
            ON CONFLICT (company_id, part_number, vehicle_make, vehicle_model, vehicle_year_from, vehicle_year_to)
            DO UPDATE SET
                compatibility_status = CASE
                    WHEN public.part_compatibility.compatibility_status = 'CONFIRMED' THEN 'CONFIRMED'
                    ELSE EXCLUDED.compatibility_status
                END,
                confidence = GREATEST(COALESCE(public.part_compatibility.confidence, 0), COALESCE(EXCLUDED.confidence, 2)),
                evidence = COALESCE(public.part_compatibility.evidence, '{}'::jsonb) || EXCLUDED.evidence,
                updated_at = now();
        END IF;
    END LOOP;

    RETURN jsonb_build_object('added', v_added, 'existing', v_existing);
END;
$function$;

REVOKE ALL ON FUNCTION public.add_vin_parts_to_inventory(uuid, jsonb, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.add_vin_parts_to_inventory(uuid, jsonb, jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.add_vin_parts_to_inventory(uuid, jsonb, jsonb) TO authenticated;
