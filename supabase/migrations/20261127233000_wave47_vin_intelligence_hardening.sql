-- ============================================================================
-- Wave 47: VIN Intelligence Deep Audit Hardening
-- ============================================================================
-- 1. get_matching_inventory_products: aggregate real stock from product_stock
--    and support normalized OEM comparison (normalize_oem_v1).
-- 2. search_by_oem: remove nonexistent p.name column, filter deleted_at IS NULL,
--    support normalize_oem_v1, and deduplicate by product_id.
-- 3. ensure_vehicle: enforce authentication & company membership guard
--    (service_role / internal cron or authenticated company member).
-- 4. add_vin_parts_to_inventory: match normalized OEM part numbers, sync
--    product_fitment alongside vehicle_products, and never downgrade CONFIRMED.
-- 5. resolve_vehicle_from_vin: single longest-prefix query instead of loop.
-- 6. external_fitment_evidence: standardize RLS policies with get_auth_companies().
-- 7. ai_part_lookup_cache: composite index for (part_number, brand, is_global).
-- ============================================================================

-- 1. get_matching_inventory_products
CREATE OR REPLACE FUNCTION public.get_matching_inventory_products(
    p_company_id uuid,
    p_vehicle_make text,
    p_vehicle_model text DEFAULT NULL::text,
    p_year integer DEFAULT NULL::integer
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path TO 'public'
AS $function$
DECLARE
    v_company uuid;
    v_result  jsonb;
BEGIN
    v_company := public.verify_company_access(p_company_id);

    SELECT jsonb_agg(row_to_json(r) ORDER BY r.compat_rank, r.name_ar)
    INTO v_result
    FROM (
        SELECT DISTINCT ON (p.id)
            p.id                                  AS product_id,
            p.sku,
            p.part_number,
            p.name_ar,
            p.brand,
            p.sale_price,
            COALESCE(
                (SELECT SUM(ps.quantity) FROM public.product_stock ps WHERE ps.product_id = p.id),
                0
            )                                     AS quantity,
            p.status,
            pc.compatibility_status,
            pc.source                             AS match_source,
            CASE pc.compatibility_status
                WHEN 'CONFIRMED'      THEN 1
                WHEN 'POSSIBLE'       THEN 2
                WHEN 'UNKNOWN'        THEN 3
                WHEN 'NOT_COMPATIBLE' THEN 4
                ELSE 5
            END                                   AS compat_rank
        FROM public.part_compatibility pc
        JOIN public.products p
            ON p.company_id = v_company
            AND p.deleted_at IS NULL
            AND (
                lower(p.part_number) = lower(pc.part_number)
                OR lower(p.sku) = lower(pc.part_number)
                OR (
                    p.part_number IS NOT NULL
                    AND pc.part_number IS NOT NULL
                    AND public.normalize_oem_v1(p.part_number) <> ''
                    AND public.normalize_oem_v1(p.part_number) = public.normalize_oem_v1(pc.part_number)
                )
            )
        WHERE pc.company_id = v_company
          AND lower(pc.vehicle_make) = lower(p_vehicle_make)
          AND (
              p_vehicle_model IS NULL
              OR pc.vehicle_model IS NULL
              OR lower(pc.vehicle_model) = lower(p_vehicle_model)
          )
          AND (
              p_year IS NULL
              OR pc.vehicle_year_from IS NULL
              OR (pc.vehicle_year_from <= p_year
                  AND (pc.vehicle_year_to IS NULL OR pc.vehicle_year_to >= p_year))
          )
        ORDER BY
            p.id,
            CASE pc.compatibility_status
                WHEN 'CONFIRMED'      THEN 1
                WHEN 'POSSIBLE'       THEN 2
                WHEN 'UNKNOWN'        THEN 3
                WHEN 'NOT_COMPATIBLE' THEN 4
                ELSE 5
            END
    ) r;

    RETURN COALESCE(v_result, '[]'::jsonb);
END;
$function$;

-- 2. search_by_oem
CREATE OR REPLACE FUNCTION public.search_by_oem(
    p_company_id uuid,
    p_search_term text,
    p_limit integer DEFAULT 20
)
RETURNS TABLE(
    product_id uuid,
    product_name text,
    product_name_ar text,
    product_sku text,
    match_quality text,
    source_number text,
    target_number text,
    brand text,
    stock_quantity numeric,
    sale_price numeric
)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_term TEXT;
    v_norm TEXT;
BEGIN
    PERFORM public.fn_assert_company_access(p_company_id);
    v_term := TRIM(COALESCE(p_search_term, ''));
    v_norm := public.normalize_oem_v1(v_term);

    IF v_term = '' THEN
        RETURN;
    END IF;

    RETURN QUERY
    WITH raw_matches AS (
        -- 1. Direct match on part_number / normalized OEM / SKU / barcode
        SELECT
            p.id AS product_id,
            p.name_ar AS product_name,
            p.name_ar AS product_name_ar,
            p.sku AS product_sku,
            'exact'::TEXT AS match_quality,
            v_term AS source_number,
            p.part_number AS target_number,
            p.brand AS brand,
            COALESCE(SUM(ps.quantity), 0) AS stock_quantity,
            p.sale_price AS sale_price
        FROM public.products p
        LEFT JOIN public.product_stock ps ON ps.product_id = p.id
        WHERE p.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND p.status = 'active'
          AND (
              p.part_number ILIKE '%' || v_term || '%'
              OR (v_norm <> '' AND public.normalize_oem_v1(p.part_number) = v_norm)
              OR p.sku ILIKE '%' || v_term || '%'
              OR p.barcode = v_term
          )
        GROUP BY p.id

        UNION ALL

        -- 2. Cross-reference matches
        SELECT
            p.id AS product_id,
            p.name_ar AS product_name,
            p.name_ar AS product_name_ar,
            p.sku AS product_sku,
            pcr.match_quality::TEXT AS match_quality,
            v_term AS source_number,
            p.part_number AS target_number,
            p.brand AS brand,
            COALESCE(SUM(ps.quantity), 0) AS stock_quantity,
            p.sale_price AS sale_price
        FROM public.product_cross_references pcr
        JOIN public.products p ON p.id = pcr.base_product_id
        LEFT JOIN public.product_stock ps ON ps.product_id = p.id
        WHERE pcr.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND p.status = 'active'
          AND EXISTS (
              SELECT 1 FROM public.products alt
              WHERE alt.id = pcr.alternative_product_id
                AND alt.deleted_at IS NULL
                AND (
                    alt.part_number ILIKE '%' || v_term || '%'
                    OR (v_norm <> '' AND public.normalize_oem_v1(alt.part_number) = v_norm)
                    OR alt.sku ILIKE '%' || v_term || '%'
                    OR alt.barcode = v_term
                )
          )
        GROUP BY p.id, pcr.match_quality

        UNION ALL

        -- 3. Alternative numbers match
        SELECT
            p.id AS product_id,
            p.name_ar AS product_name,
            p.name_ar AS product_name_ar,
            p.sku AS product_sku,
            'partial'::TEXT AS match_quality,
            v_term AS source_number,
            p.alternative_numbers AS target_number,
            p.brand AS brand,
            COALESCE(SUM(ps.quantity), 0) AS stock_quantity,
            p.sale_price AS sale_price
        FROM public.products p
        LEFT JOIN public.product_stock ps ON ps.product_id = p.id
        WHERE p.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND p.status = 'active'
          AND p.alternative_numbers ILIKE '%' || v_term || '%'
        GROUP BY p.id

        UNION ALL

        -- 4. Supplier part number match
        SELECT
            p.id AS product_id,
            p.name_ar AS product_name,
            p.name_ar AS product_name_ar,
            p.sku AS product_sku,
            'partial'::TEXT AS match_quality,
            v_term AS source_number,
            sp.supplier_part_number AS target_number,
            p.brand AS brand,
            COALESCE(SUM(ps.quantity), 0) AS stock_quantity,
            p.sale_price AS sale_price
        FROM public.supplier_prices sp
        JOIN public.products p ON p.id = sp.product_id
        LEFT JOIN public.product_stock ps ON ps.product_id = p.id
        WHERE sp.company_id = p_company_id
          AND p.deleted_at IS NULL
          AND p.status = 'active'
          AND (
              sp.supplier_part_number ILIKE '%' || v_term || '%'
              OR (v_norm <> '' AND public.normalize_oem_v1(sp.supplier_part_number) = v_norm)
          )
        GROUP BY p.id, sp.supplier_part_number
    ),
    deduped AS (
        SELECT DISTINCT ON (rm.product_id)
            rm.product_id,
            rm.product_name,
            rm.product_name_ar,
            rm.product_sku,
            rm.match_quality,
            rm.source_number,
            rm.target_number,
            rm.brand,
            rm.stock_quantity,
            rm.sale_price,
            CASE rm.match_quality
                WHEN 'exact' THEN 1
                WHEN 'oem' THEN 2
                WHEN 'aftermarket' THEN 3
                ELSE 4
            END AS match_rank
        FROM raw_matches rm
        ORDER BY
            rm.product_id,
            CASE rm.match_quality
                WHEN 'exact' THEN 1
                WHEN 'oem' THEN 2
                WHEN 'aftermarket' THEN 3
                ELSE 4
            END,
            rm.stock_quantity DESC
    )
    SELECT
        d.product_id,
        d.product_name,
        d.product_name_ar,
        d.product_sku,
        d.match_quality,
        d.source_number,
        d.target_number,
        d.brand,
        d.stock_quantity,
        d.sale_price
    FROM deduped d
    ORDER BY d.match_rank ASC, d.stock_quantity DESC
    LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100));
END;
$function$;

-- 3. ensure_vehicle
CREATE OR REPLACE FUNCTION public.ensure_vehicle(
    p_make text,
    p_model text DEFAULT NULL::text,
    p_year integer DEFAULT NULL::integer,
    p_engine text DEFAULT NULL::text,
    p_body_type text DEFAULT NULL::text,
    p_drive_type text DEFAULT NULL::text,
    p_fuel_type text DEFAULT NULL::text,
    p_transmission text DEFAULT NULL::text,
    p_region text DEFAULT NULL::text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_id            UUID;
    v_model         TEXT;
    v_year          INTEGER;
    v_claims        TEXT;
    v_uid           UUID;
    v_is_privileged BOOLEAN;
BEGIN
    v_claims := current_setting('request.jwt.claims', true);
    v_is_privileged := (
        v_claims IS NOT NULL
        AND btrim(v_claims) <> ''
        AND left(btrim(v_claims), 1) = '{'
        AND (v_claims::jsonb ->> 'role') = 'service_role'
    ) OR (
        (v_claims IS NULL OR btrim(v_claims) = '')
        AND session_user IN ('postgres', 'supabase_admin')
    );

    IF NOT v_is_privileged THEN
        v_uid := auth.uid();
        IF v_uid IS NULL OR NOT EXISTS (
            SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = v_uid
        ) THEN
            RAISE EXCEPTION 'Authentication and company membership required' USING ERRCODE = '42501';
        END IF;
    END IF;

    IF NULLIF(TRIM(COALESCE(p_make, '')), '') IS NULL THEN
        RAISE EXCEPTION 'Vehicle make is required' USING ERRCODE = '22023';
    END IF;

    v_model := COALESCE(NULLIF(TRIM(p_model), ''), '');
    v_year  := COALESCE(p_year, 0);

    SELECT id INTO v_id
    FROM public.vehicles
    WHERE lower(make) = lower(TRIM(p_make))
      AND (p_model IS NULL OR lower(COALESCE(model, '')) = lower(TRIM(p_model)))
      AND (
            p_year IS NULL
            OR year_start = 0
            OR (year_start <= p_year AND year_end >= p_year)
          )
      AND deleted_at IS NULL
    LIMIT 1;

    IF v_id IS NOT NULL THEN
        RETURN v_id;
    END IF;

    INSERT INTO public.vehicles (
        make, model, year_start, year_end,
        engine, body_type, drive_type, fuel_type, transmission, region
    ) VALUES (
        TRIM(p_make), v_model, v_year, v_year,
        p_engine, p_body_type, p_drive_type, p_fuel_type, p_transmission, p_region
    )
    RETURNING id INTO v_id;

    RETURN v_id;
END;
$function$;

-- 4. add_vin_parts_to_inventory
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
    v_source         text;
    v_part_no        text;
    v_norm_part_no   text;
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
        v_norm_part_no   := public.normalize_oem_v1(v_part_no);
        v_purchase_price := COALESCE(NULLIF(v_part->>'purchase_price', '')::numeric, 0);
        v_sale_price     := COALESCE(NULLIF(v_part->>'sale_price', '')::numeric, 0);

        v_product_id := NULL;
        IF v_part_no IS NOT NULL THEN
            SELECT p.id INTO v_product_id
            FROM public.products p
            WHERE p.company_id = v_company
              AND p.deleted_at IS NULL
              AND (
                  lower(p.part_number) = lower(v_part_no)
                  OR (v_norm_part_no <> '' AND public.normalize_oem_v1(p.part_number) = v_norm_part_no)
              )
            ORDER BY p.created_at ASC
            LIMIT 1;
            IF v_product_id IS NOT NULL THEN
                v_existing := v_existing + 1;
            END IF;
        END IF;

        IF v_product_id IS NULL THEN
            v_base   := left(upper(regexp_replace(COALESCE(v_part_no, ''), '[^A-Z0-9]', '', 'g')), 24);
            v_suffix := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
            v_sku := CASE WHEN v_base <> '' THEN 'VIN-' || v_base || '-' || v_suffix ELSE 'VIN-' || v_suffix END;

            INSERT INTO public.products (
                company_id, name_ar, sku, part_number, brand,
                sale_price, purchase_price, cost_price, min_stock_level, unit, status
            ) VALUES (
                v_company,
                COALESCE(NULLIF(v_part->>'description', ''), v_part_no, 'قطعة غيار'),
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

        INSERT INTO public.part_compatibility (
            company_id, part_number, manufacturer,
            vehicle_make, vehicle_model, vehicle_year_from, vehicle_year_to,
            compatibility_status, source, confidence, evidence
        ) VALUES (
            v_company,
            COALESCE(v_part_no, v_sku),
            NULLIF(v_part->>'manufacturer', ''),
            v_make, v_model, v_year_from, v_year_to,
            'POSSIBLE', v_source, 2,
            jsonb_build_object('method', 'add_vin_parts_to_inventory')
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
    END LOOP;

    RETURN jsonb_build_object('added', v_added, 'existing', v_existing);
END;
$function$;

-- 5. resolve_vehicle_from_vin
CREATE OR REPLACE FUNCTION public.resolve_vehicle_from_vin(p_vin text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_normalized TEXT;
    v_vehicle    jsonb;
BEGIN
    v_normalized := upper(regexp_replace(COALESCE(p_vin, ''), '[^A-HJ-NPR-Z0-9]', '', 'g'));

    IF length(v_normalized) < 3 THEN
        RETURN jsonb_build_object('found', false, 'vin', v_normalized, 'vehicle', NULL::jsonb);
    END IF;

    SELECT row_to_json(v)::jsonb INTO v_vehicle
    FROM public.vehicles v
    WHERE v.deleted_at IS NULL
      AND v.vin_prefix IS NOT NULL
      AND length(v.vin_prefix) >= 3
      AND NULLIF(TRIM(COALESCE(v.model, '')), '') IS NOT NULL
      AND v_normalized LIKE v.vin_prefix || '%'
    ORDER BY length(v.vin_prefix) DESC
    LIMIT 1;

    RETURN jsonb_build_object(
        'found', v_vehicle IS NOT NULL,
        'vin', v_normalized,
        'vehicle', v_vehicle
    );
END;
$function$;

-- 6. external_fitment_evidence RLS standardization
DROP POLICY IF EXISTS ext_fit_select ON public.external_fitment_evidence;
DROP POLICY IF EXISTS ext_fit_insert ON public.external_fitment_evidence;
DROP POLICY IF EXISTS ext_fit_update ON public.external_fitment_evidence;
DROP POLICY IF EXISTS ext_fit_delete ON public.external_fitment_evidence;

CREATE POLICY ext_fit_select ON public.external_fitment_evidence
    FOR SELECT TO authenticated
    USING (company_id IN (SELECT public.get_auth_companies()));

CREATE POLICY ext_fit_insert ON public.external_fitment_evidence
    FOR INSERT TO authenticated
    WITH CHECK (company_id IN (SELECT public.get_auth_companies()));

CREATE POLICY ext_fit_update ON public.external_fitment_evidence
    FOR UPDATE TO authenticated
    USING (company_id IN (SELECT public.get_auth_companies()))
    WITH CHECK (
        company_id IN (SELECT public.get_auth_companies())
        AND public.user_is_admin_or_manager(company_id)
    );

CREATE POLICY ext_fit_delete ON public.external_fitment_evidence
    FOR DELETE TO authenticated
    USING (
        company_id IN (SELECT public.get_auth_companies())
        AND public.get_user_role(company_id) = 'admin'::text
    );

-- 7. Composite cache lookup index
CREATE INDEX IF NOT EXISTS idx_ai_cache_part_brand_global
    ON public.ai_part_lookup_cache (part_number, brand, is_global);
