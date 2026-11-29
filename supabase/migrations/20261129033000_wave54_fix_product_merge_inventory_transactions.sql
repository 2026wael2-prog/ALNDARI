-- Wave 54: Fix product merge RPC to reassign inventory_transactions (Item Movement Card)
-- and stop polluting alternative_numbers with auto-generated SKUs (VIN-/SKU-/PRD-/AUTO-).
CREATE OR REPLACE FUNCTION public.fn_merge_duplicate_product_v2(
  p_company_id uuid,
  p_master_id uuid,
  p_duplicate_ids uuid[],
  p_overrides jsonb DEFAULT '{}'::jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_master          record;
  v_dup             record;
  v_dup_ids         uuid[];
  v_dup_id          uuid;
  v_lock_count      integer := 0;
  v_moved_stock     numeric := 0;
  v_row_stock       numeric := 0;
  v_moved_invoices  integer := 0;
  v_row_invoices    integer := 0;
  v_moved_txns      integer := 0;
  v_row_txns        integer := 0;
  v_dup_skus        text[] := ARRAY[]::text[];
  v_raw_alt_tokens  text[] := ARRAY[]::text[];
  v_clean_alts      text[] := ARRAY[]::text[];
  v_seen_norms      text[] := ARRAY[]::text[];
  v_tok             text;
  v_norm            text;
  v_final_name      text;
  v_final_pn        text;
  v_final_brand     text;
  v_final_size      text;
  v_final_barcode   text;
  v_final_desc      text;
  v_final_specs     text;
  v_final_cat_id    uuid;
  v_final_img       text;
  v_final_loc       text;
  v_final_origin    text;
  v_final_grade     text;
  v_final_cost      numeric;
  v_final_purch     numeric;
  v_final_sale      numeric;
  v_final_alts      text;
  v_master_norm_pn  text;
  v_master_norm_sku text;
  v_overrides       jsonb := COALESCE(p_overrides, '{}'::jsonb);
  v_claims          text;
  v_is_privileged   boolean;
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

  IF NOT v_is_privileged AND auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT v_is_privileged AND NOT public.user_is_admin_or_manager(p_company_id) THEN
    RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية دمج المنتجات' USING ERRCODE = '42501';
  END IF;

  IF p_master_id IS NULL THEN
    RAISE EXCEPTION 'معرّف الصنف الرئيسي مطلوب' USING ERRCODE = '22023';
  END IF;

  SELECT ARRAY(
    SELECT DISTINCT x
    FROM unnest(COALESCE(p_duplicate_ids, ARRAY[]::uuid[])) AS x
    WHERE x IS NOT NULL
    ORDER BY x
  ) INTO v_dup_ids;

  IF COALESCE(array_length(v_dup_ids, 1), 0) = 0 THEN
    RAISE EXCEPTION 'يجب اختيار صنف مكرر واحد على الأقل للدمج' USING ERRCODE = '22023';
  END IF;

  IF p_master_id = ANY(v_dup_ids) THEN
    RAISE EXCEPTION 'لا يمكن دمج الصنف الرئيسي مع نفسه' USING ERRCODE = '22023';
  END IF;

  PERFORM 1
  FROM public.products
  WHERE company_id = p_company_id
    AND deleted_at IS NULL
    AND id = ANY(array_append(v_dup_ids, p_master_id))
  ORDER BY id
  FOR UPDATE;

  GET DIAGNOSTICS v_lock_count = ROW_COUNT;
  IF v_lock_count <> (1 + array_length(v_dup_ids, 1)) THEN
    RAISE EXCEPTION 'أحد الأصناف المحددة غير موجود أو تم دمجه/أرشفته مسبقاً' USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO v_master
  FROM public.products
  WHERE id = p_master_id AND company_id = p_company_id AND deleted_at IS NULL;

  v_final_name    := v_master.name_ar;
  v_final_pn      := v_master.part_number;
  v_final_brand   := v_master.brand;
  v_final_size    := v_master.size;
  v_final_barcode := v_master.barcode;
  v_final_desc    := v_master.description;
  v_final_specs   := v_master.specifications;
  v_final_cat_id  := v_master.category_id;
  v_final_img     := v_master.image_url;
  v_final_loc     := v_master.location;
  v_final_origin  := v_master.origin_country;
  v_final_grade   := v_master.quality_grade;
  v_final_cost    := v_master.cost_price;
  v_final_purch   := v_master.purchase_price;
  v_final_sale    := v_master.sale_price;

  PERFORM set_config('app.reposting_doc', 'true', true);

  IF NULLIF(TRIM(COALESCE(v_master.alternative_numbers, '')), '') IS NOT NULL THEN
    SELECT array_cat(v_raw_alt_tokens, regexp_split_to_array(v_master.alternative_numbers, '[,/،;\r\n]+'))
    INTO v_raw_alt_tokens;
  END IF;

  FOREACH v_dup_id IN ARRAY v_dup_ids LOOP
    SELECT * INTO v_dup
    FROM public.products
    WHERE id = v_dup_id AND company_id = p_company_id AND deleted_at IS NULL;

    v_dup_skus := array_append(v_dup_skus, COALESCE(v_dup.sku, ''));

    SELECT COALESCE(SUM(quantity), 0) INTO v_row_stock
    FROM public.product_stock
    WHERE company_id = p_company_id AND product_id = v_dup_id;
    v_moved_stock := v_moved_stock + v_row_stock;

    INSERT INTO public.product_stock (
      company_id, product_id, warehouse_id, quantity, reserved_quantity, damaged_quantity, weighted_avg_cost
    )
    SELECT
      company_id, p_master_id, warehouse_id, quantity,
      COALESCE(reserved_quantity, 0), COALESCE(damaged_quantity, 0), weighted_avg_cost
    FROM public.product_stock
    WHERE company_id = p_company_id
      AND product_id = v_dup_id
      AND (quantity <> 0 OR COALESCE(reserved_quantity, 0) <> 0 OR COALESCE(damaged_quantity, 0) <> 0)
    ON CONFLICT (product_id, warehouse_id) DO UPDATE SET
      weighted_avg_cost = CASE
        WHEN (GREATEST(public.product_stock.quantity, 0) + GREATEST(EXCLUDED.quantity, 0)) > 0
             AND COALESCE(public.product_stock.weighted_avg_cost, 0) > 0
             AND COALESCE(EXCLUDED.weighted_avg_cost, 0) > 0 THEN
          ROUND(
            (
              GREATEST(public.product_stock.quantity, 0) * public.product_stock.weighted_avg_cost
              + GREATEST(EXCLUDED.quantity, 0) * EXCLUDED.weighted_avg_cost
            ) / (GREATEST(public.product_stock.quantity, 0) + GREATEST(EXCLUDED.quantity, 0)),
            4
          )
        WHEN COALESCE(public.product_stock.weighted_avg_cost, 0) > 0 THEN public.product_stock.weighted_avg_cost
        ELSE EXCLUDED.weighted_avg_cost
      END,
      quantity = public.product_stock.quantity + EXCLUDED.quantity,
      reserved_quantity = COALESCE(public.product_stock.reserved_quantity, 0) + COALESCE(EXCLUDED.reserved_quantity, 0),
      damaged_quantity = COALESCE(public.product_stock.damaged_quantity, 0) + COALESCE(EXCLUDED.damaged_quantity, 0),
      updated_at = now();

    UPDATE public.product_stock
    SET quantity = 0, reserved_quantity = 0, damaged_quantity = 0, updated_at = now()
    WHERE company_id = p_company_id AND product_id = v_dup_id;

    INSERT INTO public.inv_stock_ledger (
      company_id, warehouse_id, product_id, quantity, average_cost, last_movement_at, created_at, updated_at
    )
    SELECT
      company_id, warehouse_id, p_master_id, quantity, average_cost, last_movement_at, now(), now()
    FROM public.inv_stock_ledger
    WHERE company_id = p_company_id AND product_id = v_dup_id AND COALESCE(quantity, 0) <> 0
    ON CONFLICT (company_id, warehouse_id, product_id) DO UPDATE SET
      quantity = public.inv_stock_ledger.quantity + EXCLUDED.quantity,
      average_cost = CASE
        WHEN COALESCE(public.inv_stock_ledger.average_cost, 0) > 0 THEN public.inv_stock_ledger.average_cost
        ELSE EXCLUDED.average_cost
      END,
      last_movement_at = GREATEST(public.inv_stock_ledger.last_movement_at, EXCLUDED.last_movement_at),
      updated_at = now();

    UPDATE public.inv_stock_ledger
    SET quantity = 0, updated_at = now()
    WHERE company_id = p_company_id AND product_id = v_dup_id;

    -- Reassign inventory_transactions (Item Movement Card history)
    UPDATE public.inventory_transactions
    SET product_id = p_master_id
    WHERE company_id = p_company_id AND product_id = v_dup_id;
    GET DIAGNOSTICS v_row_txns = ROW_COUNT;
    v_moved_txns := v_moved_txns + v_row_txns;

    -- Reassign document line items
    UPDATE public.invoice_items
    SET product_id = p_master_id
    WHERE company_id = p_company_id AND product_id = v_dup_id;
    GET DIAGNOSTICS v_row_invoices = ROW_COUNT;
    v_moved_invoices := v_moved_invoices + v_row_invoices;

    UPDATE public.quotation_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.stock_transfer_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.stock_transfer_requests SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_quotation_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_rfq_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_purchase_order_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_goods_receipt_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_contract_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_purchase_invoice_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.prc_purchase_request_items SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.supplier_price_history SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.inv_demand_forecasts SET product_id = p_master_id WHERE product_id = v_dup_id;
    UPDATE public.inv_intelligence_recommendations SET product_id = p_master_id WHERE product_id = v_dup_id;

    UPDATE public.audit_items d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.audit_items m
        WHERE m.session_id = d.session_id AND m.product_id = p_master_id
      );

    UPDATE public.prc_supplier_products d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.prc_supplier_products m
        WHERE m.company_id = d.company_id AND m.supplier_id = d.supplier_id AND m.product_id = p_master_id
      );

    UPDATE public.product_fitment d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_fitment m
        WHERE m.product_id = p_master_id AND m.vehicle_id = d.vehicle_id
      );

    UPDATE public.product_uoms d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_uoms m
        WHERE m.product_id = p_master_id AND m.uom_name = d.uom_name
      );

    UPDATE public.vehicle_products d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.vehicle_products m
        WHERE m.vehicle_id = d.vehicle_id AND m.product_id = p_master_id
      );

    UPDATE public.product_supplier_prices d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_supplier_prices m
        WHERE m.product_id = p_master_id AND m.supplier_id = d.supplier_id
      );

    UPDATE public.inv_daily_availability_snapshots d
    SET product_id = p_master_id
    WHERE d.product_id = v_dup_id
      AND NOT EXISTS (
        SELECT 1 FROM public.inv_daily_availability_snapshots m
        WHERE m.company_id = d.company_id
          AND m.product_id = p_master_id
          AND m.warehouse_id = d.warehouse_id
          AND m.snapshot_date = d.snapshot_date
      );

    UPDATE public.product_kit_items d
    SET kit_product_id = p_master_id
    WHERE d.kit_product_id = v_dup_id
      AND d.component_product_id <> p_master_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_kit_items m
        WHERE m.kit_product_id = p_master_id AND m.component_product_id = d.component_product_id
      );

    UPDATE public.product_kit_items d
    SET component_product_id = p_master_id
    WHERE d.component_product_id = v_dup_id
      AND d.kit_product_id <> p_master_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_kit_items m
        WHERE m.kit_product_id = d.kit_product_id AND m.component_product_id = p_master_id
      );

    UPDATE public.product_cross_references d
    SET base_product_id = p_master_id
    WHERE d.base_product_id = v_dup_id
      AND d.alternative_product_id <> p_master_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_cross_references m
        WHERE m.company_id = d.company_id
          AND LEAST(m.base_product_id, m.alternative_product_id) = LEAST(p_master_id, d.alternative_product_id)
          AND GREATEST(m.base_product_id, m.alternative_product_id) = GREATEST(p_master_id, d.alternative_product_id)
      );

    UPDATE public.product_cross_references d
    SET alternative_product_id = p_master_id
    WHERE d.alternative_product_id = v_dup_id
      AND d.base_product_id <> p_master_id
      AND NOT EXISTS (
        SELECT 1 FROM public.product_cross_references m
        WHERE m.company_id = d.company_id
          AND LEAST(m.base_product_id, m.alternative_product_id) = LEAST(d.base_product_id, p_master_id)
          AND GREATEST(m.base_product_id, m.alternative_product_id) = GREATEST(d.base_product_id, p_master_id)
      );

    -- Collect duplicate part_number / barcode / alternative_numbers (exclude internal SKUs)
    IF NULLIF(TRIM(COALESCE(v_dup.alternative_numbers, '')), '') IS NOT NULL THEN
      SELECT array_cat(v_raw_alt_tokens, regexp_split_to_array(v_dup.alternative_numbers, '[,/،;\r\n]+'))
      INTO v_raw_alt_tokens;
    END IF;
    IF NULLIF(TRIM(COALESCE(v_dup.part_number, '')), '') IS NOT NULL THEN
      v_raw_alt_tokens := array_append(v_raw_alt_tokens, TRIM(v_dup.part_number));
    END IF;
    IF NULLIF(TRIM(COALESCE(v_dup.barcode, '')), '') IS NOT NULL THEN
      v_raw_alt_tokens := array_append(v_raw_alt_tokens, TRIM(v_dup.barcode));
    END IF;

    v_final_pn      := COALESCE(NULLIF(TRIM(v_final_pn), ''), NULLIF(TRIM(v_dup.part_number), ''));
    v_final_brand   := COALESCE(NULLIF(TRIM(v_final_brand), ''), NULLIF(TRIM(v_dup.brand), ''));
    v_final_size    := COALESCE(NULLIF(TRIM(v_final_size), ''), NULLIF(TRIM(v_dup.size), ''));
    v_final_barcode := COALESCE(NULLIF(TRIM(v_final_barcode), ''), NULLIF(TRIM(v_dup.barcode), ''));
    v_final_desc    := COALESCE(NULLIF(TRIM(v_final_desc), ''), NULLIF(TRIM(v_dup.description), ''));
    v_final_specs   := COALESCE(NULLIF(TRIM(v_final_specs), ''), NULLIF(TRIM(v_dup.specifications), ''));
    v_final_cat_id  := COALESCE(v_final_cat_id, v_dup.category_id);
    v_final_img     := COALESCE(NULLIF(TRIM(v_final_img), ''), NULLIF(TRIM(v_dup.image_url), ''));
    v_final_loc     := COALESCE(NULLIF(TRIM(v_final_loc), ''), NULLIF(TRIM(v_dup.location), ''));
    v_final_origin  := COALESCE(NULLIF(TRIM(v_final_origin), ''), NULLIF(TRIM(v_dup.origin_country), ''));
    v_final_grade   := COALESCE(NULLIF(TRIM(v_final_grade), ''), NULLIF(TRIM(v_dup.quality_grade), ''));
    v_final_cost    := CASE WHEN COALESCE(v_final_cost, 0) > 0 THEN v_final_cost ELSE COALESCE(v_dup.cost_price, 0) END;
    v_final_purch   := CASE WHEN COALESCE(v_final_purch, 0) > 0 THEN v_final_purch ELSE COALESCE(v_dup.purchase_price, 0) END;
    v_final_sale    := CASE WHEN COALESCE(v_final_sale, 0) > 0 THEN v_final_sale ELSE COALESCE(v_dup.sale_price, 0) END;

    UPDATE public.products
    SET status = 'archived',
        deleted_at = now(),
        updated_at = now()
    WHERE id = v_dup_id;
  END LOOP;

  IF v_overrides ? 'name_ar' AND NULLIF(TRIM(v_overrides->>'name_ar'), '') IS NOT NULL THEN
    v_final_name := TRIM(v_overrides->>'name_ar');
  END IF;
  IF v_overrides ? 'part_number' THEN
    v_final_pn := NULLIF(TRIM(v_overrides->>'part_number'), '');
  END IF;
  IF v_overrides ? 'brand' THEN
    v_final_brand := NULLIF(TRIM(v_overrides->>'brand'), '');
  END IF;
  IF v_overrides ? 'size' THEN
    v_final_size := NULLIF(TRIM(v_overrides->>'size'), '');
  END IF;
  IF v_overrides ? 'alternative_numbers' AND NULLIF(TRIM(v_overrides->>'alternative_numbers'), '') IS NOT NULL THEN
    SELECT array_cat(regexp_split_to_array(v_overrides->>'alternative_numbers', '[,/،;\r\n]+'), v_raw_alt_tokens)
    INTO v_raw_alt_tokens;
  END IF;

  v_master_norm_pn  := public.normalize_oem_v1(COALESCE(v_final_pn, ''));
  v_master_norm_sku := public.normalize_oem_v1(COALESCE(v_master.sku, ''));

  FOREACH v_tok IN ARRAY v_raw_alt_tokens LOOP
    v_tok := TRIM(COALESCE(v_tok, ''));
    IF v_tok = '' OR v_tok IN ('-', '--', '---', '0', '.') THEN
      CONTINUE;
    END IF;
    IF v_tok ~* '^(VIN|SKU|PRD|AUTO)-' THEN
      CONTINUE;
    END IF;
    v_norm := public.normalize_oem_v1(v_tok);
    IF v_norm = '' THEN
      CONTINUE;
    END IF;
    IF v_norm = v_master_norm_pn OR v_norm = v_master_norm_sku THEN
      CONTINUE;
    END IF;
    IF NOT (v_norm = ANY(v_seen_norms)) THEN
      v_seen_norms := array_append(v_seen_norms, v_norm);
      v_clean_alts := array_append(v_clean_alts, v_tok);
    END IF;
  END LOOP;

  IF v_overrides ? 'alternative_numbers' AND NULLIF(TRIM(v_overrides->>'alternative_numbers'), '') IS NULL AND COALESCE(array_length(v_clean_alts, 1), 0) = 0 THEN
    v_final_alts := NULL;
  ELSE
    v_final_alts := NULLIF(array_to_string(v_clean_alts, ', '), '');
  END IF;

  UPDATE public.products
  SET name_ar             = v_final_name,
      part_number         = v_final_pn,
      brand               = v_final_brand,
      size                = v_final_size,
      barcode             = v_final_barcode,
      description         = v_final_desc,
      specifications      = v_final_specs,
      category_id         = v_final_cat_id,
      image_url           = v_final_img,
      location            = v_final_loc,
      origin_country      = v_final_origin,
      quality_grade       = v_final_grade,
      alternative_numbers = COALESCE(v_final_alts, alternative_numbers),
      cost_price          = v_final_cost,
      purchase_price      = v_final_purch,
      sale_price          = v_final_sale,
      updated_by          = COALESCE(auth.uid(), updated_by),
      updated_at          = now()
  WHERE id = p_master_id;

  BEGIN
    PERFORM public.audit_write(
      'product_merged',
      'products',
      p_master_id,
      p_company_id,
      jsonb_build_object(
        'master_id', p_master_id,
        'master_sku', v_master.sku,
        'master_name', v_final_name,
        'duplicate_ids', to_jsonb(v_dup_ids),
        'duplicate_skus', to_jsonb(v_dup_skus),
        'moved_stock_qty', v_moved_stock,
        'moved_invoice_items', v_moved_invoices,
        'moved_transactions', v_moved_txns,
        'overrides_applied', v_overrides
      )
    );
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;

  RETURN jsonb_build_object(
    'success', true,
    'master_id', p_master_id,
    'master_sku', v_master.sku,
    'master_name', v_final_name,
    'merged_count', array_length(v_dup_ids, 1),
    'duplicate_ids', to_jsonb(v_dup_ids),
    'duplicate_skus', to_jsonb(v_dup_skus),
    'moved_stock_qty', v_moved_stock,
    'moved_invoice_items', v_moved_invoices,
    'moved_transactions', v_moved_txns,
    'alternative_numbers', v_final_alts
  );
END;
$function$;
