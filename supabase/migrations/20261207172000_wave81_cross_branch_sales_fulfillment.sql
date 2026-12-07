-- ============================================================================
-- Wave 81: Cross-Branch Sales Fulfillment (Atomic Inter-Branch Sales at Cost)
-- ============================================================================
-- 1. Adds source_warehouse_id & source_branch_id to public.invoice_items for
--    per-line cross-branch fulfillment (supports mixed invoices seamlessly).
-- 2. Creates public.interbranch_fulfillment_orders with strict RLS + indexes.
-- 3. Upgrades commit_sales_invoice_v2 (exact same signature — 0 SQL overloads):
--    - Row-level FOR UPDATE lock on fulfilling branch product_stock to prevent
--      negative stock & race conditions.
--    - Atomic per-branch balanced JE on 3300 (Inter-Branch Current) <-> 1200
--      (Inventory) at SAR cost_price so both branches & consolidated BS balance.
--    - Inserts interbranch_fulfillment_orders for real-time warehouse dispatch.
-- 4. Upgrades void_invoice to automatically reverse interbranch_fulfillment JEs
--    and cancel interbranch_fulfillment_orders (stock already returns to source
--    warehouse via fn_reverse_inventory_for_reference).
-- 5. Adds get_cross_branch_product_stock & update_interbranch_fulfillment_status.
-- ============================================================================

-- 1) Per-line fulfillment source columns on invoice_items
ALTER TABLE public.invoice_items
  ADD COLUMN IF NOT EXISTS source_warehouse_id uuid NULL REFERENCES public.warehouses(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS source_branch_id uuid NULL REFERENCES public.branches(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_invoice_items_source_branch
  ON public.invoice_items (company_id, source_branch_id)
  WHERE source_branch_id IS NOT NULL;

-- 2) Inter-Branch Fulfillment Orders table
CREATE TABLE IF NOT EXISTS public.interbranch_fulfillment_orders (
  id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  invoice_id uuid NOT NULL REFERENCES public.invoices(id) ON DELETE CASCADE,
  invoice_item_id uuid NOT NULL REFERENCES public.invoice_items(id) ON DELETE CASCADE,
  selling_branch_id uuid NOT NULL REFERENCES public.branches(id),
  fulfilling_branch_id uuid NOT NULL REFERENCES public.branches(id),
  fulfilling_warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  product_id uuid NOT NULL REFERENCES public.products(id),
  quantity numeric(14,4) NOT NULL CHECK (quantity > 0),
  unit_cost numeric(14,4) NOT NULL DEFAULT 0,
  total_cost numeric(14,2) NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'pending_pickup'
    CHECK (status IN ('pending_pickup', 'dispatched', 'delivered', 'cancelled')),
  transfer_je_id uuid NULL REFERENCES public.journal_entries(id) ON DELETE SET NULL,
  notes text NULL,
  created_by uuid NULL,
  dispatched_by uuid NULL,
  dispatched_at timestamptz NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_ibf_company_fulfilling_status
  ON public.interbranch_fulfillment_orders (company_id, fulfilling_branch_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_ibf_company_selling_status
  ON public.interbranch_fulfillment_orders (company_id, selling_branch_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_ibf_invoice_id
  ON public.interbranch_fulfillment_orders (invoice_id);

ALTER TABLE public.interbranch_fulfillment_orders ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ibf_select_company ON public.interbranch_fulfillment_orders;
CREATE POLICY ibf_select_company
  ON public.interbranch_fulfillment_orders
  FOR SELECT TO authenticated
  USING (
    company_id IN (
      SELECT ucr.company_id FROM public.user_company_roles ucr WHERE ucr.user_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS ibf_modify_company ON public.interbranch_fulfillment_orders;
CREATE POLICY ibf_modify_company
  ON public.interbranch_fulfillment_orders
  FOR ALL TO authenticated
  USING (
    company_id IN (
      SELECT ucr.company_id FROM public.user_company_roles ucr
      WHERE ucr.user_id = auth.uid()
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier', 'warehouse')
    )
  )
  WITH CHECK (
    company_id IN (
      SELECT ucr.company_id FROM public.user_company_roles ucr
      WHERE ucr.user_id = auth.uid()
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier', 'warehouse')
    )
  );

-- 3) Upgrade commit_sales_invoice_v2 with atomic Cross-Branch Fulfillment at Cost
CREATE OR REPLACE FUNCTION public.commit_sales_invoice_v2(
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date,
  p_items jsonb,
  p_payment_type text DEFAULT 'cash'::text,
  p_notes text DEFAULT NULL::text,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_idempotency_key text DEFAULT NULL::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_payment_account_id uuid DEFAULT NULL::uuid,
  p_paid_amount numeric DEFAULT 0
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice_id uuid;
  v_invoice_item_id uuid;
  v_invoice_number text;
  v_item record;
  v_product_name text;
  v_product_sku text;
  v_item_type text;
  v_db_price numeric;
  v_db_cost numeric;
  v_sale_cost numeric;
  v_unit_base numeric;
  v_net_unit_base numeric;
  v_last_sale_price_base numeric;
  v_min_allowed_price numeric;
  v_currency text;
  v_eff_rate numeric;
  v_line_net numeric;
  v_line_tax numeric;
  v_line_total numeric;
  v_doc_subtotal numeric := 0;
  v_doc_tax numeric := 0;
  v_doc_discount numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_tax numeric := 0;
  v_base_discount numeric := 0;
  v_base_total numeric := 0;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_source_branch_id uuid;
  v_avail_qty numeric;
  v_line_cost_total numeric;
  v_acc_1200 uuid;
  v_acc_3300 uuid;
  v_fy_id uuid;
  v_ibf_je_id uuid;
  v_party_name text;
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT company_id INTO v_company_id FROM public.user_profiles WHERE id = v_user_id;
  IF v_company_id IS NOT NULL THEN
    p_branch_id := public.fn_resolve_authorized_branch(v_company_id, p_branch_id);
  END IF;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'User not associated with any company' USING ERRCODE = '42501';
  END IF;

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id INTO v_invoice_id FROM public.invoices
    WHERE company_id = v_company_id AND idempotency_key = p_idempotency_key;
    IF FOUND THEN
      RETURN v_invoice_id;
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي الفاتورة على صنف واحد على الأقل';
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id
    AND p_invoice_date BETWEEN start_date AND end_date
    AND is_closed = false
  ORDER BY start_date DESC LIMIT 1;

  IF v_fy_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)', p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر الصرف يجب أن يكون أكبر من صفر' USING ERRCODE = '23514';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    PERFORM public.fn_assert_active_currency_treasury_account(p_payment_account_id, v_company_id, v_currency, 'p_payment_account_id');
  END IF;

  IF p_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = p_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL
    LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL
    LIMIT 1;
  END IF;

  IF p_party_id IS NOT NULL THEN
    SELECT name INTO v_party_name FROM public.parties WHERE id = p_party_id AND company_id = v_company_id;
  END IF;

  -- Lookup Inventory (1200) and Inter-Branch Current (3300) accounts once
  SELECT id INTO v_acc_1200 FROM public.accounts WHERE company_id = v_company_id AND code = '1200' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_3300 FROM public.accounts WHERE company_id = v_company_id AND code = '3300' AND deleted_at IS NULL LIMIT 1;

  -- Pass 1: Validation & totals
  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, source_warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;

    SELECT name_ar, sku, COALESCE(item_type, 'product'), sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0)
    INTO v_product_name, v_product_sku, v_item_type, v_db_price, v_db_cost
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
    END IF;

    v_unit_base := ROUND(v_item.unit_price * v_eff_rate, 4);

    IF v_item_type <> 'service' THEN
      IF v_currency = 'SAR' AND v_db_price > 0 AND v_item.unit_price >= 1500 AND (v_item.unit_price / v_db_price) >= 25 THEN
        RAISE EXCEPTION 'currency_inversion_detected: سعر الوحدة المدخل (% ر.س) للصنف "%" أعلى من سعر الكتالوج (% ر.س) بأكثر من 25 ضعفاً. يبدو أن السعر مدخل بالريال اليمني ولكن تم حفظ العملة كالريال السعودي.',
          ROUND(v_item.unit_price, 2), COALESCE(v_product_name, v_product_sku), ROUND(v_db_price, 2)
          USING ERRCODE = '23514';
      END IF;

      IF COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin') AND NOT is_super_admin() THEN
        v_min_allowed_price := v_db_price * 0.7;
        IF v_unit_base < v_min_allowed_price THEN
          RAISE EXCEPTION 'سعر البيع (% ر.س) أقل من الحد الأدنى المسموح به (% ر.س) للصنف "%"',
            ROUND(v_unit_base, 2), ROUND(v_min_allowed_price, 2), COALESCE(v_product_name, v_product_sku);
        END IF;
      END IF;
    END IF;

    IF v_item.tax_rate IS NOT NULL AND (v_item.tax_rate < 0 OR v_item.tax_rate > 100) THEN
      RAISE EXCEPTION 'نسبة الضريبة غير صحيحة (%) للصنف "%"', v_item.tax_rate, COALESCE(v_product_name, v_product_sku);
    END IF;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + round(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + round(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  v_invoice_number := public.generate_invoice_number(v_company_id, 'sale', p_branch_id);
  v_is_cash := coalesce(p_payment_type, 'cash') <> 'credit';

  IF v_is_cash THEN
    v_actual_paid := v_base_total;
    v_status := 'paid';
  ELSE
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    IF v_actual_paid >= v_base_total AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_actual_paid > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  INSERT INTO public.invoices (
    company_id, invoice_number, party_id, issue_date, due_date,
    subtotal_document_amount, total_document_amount,
    subtotal, total_amount, tax_amount, discount_amount,
    payment_method, payment_account_id, status, notes, type,
    created_by, currency_code, exchange_rate, idempotency_key, branch_id, paid_amount
  ) VALUES (
    v_company_id, v_invoice_number, p_party_id, p_invoice_date, p_due_date,
    0, 0,
    0, 0, 0, 0,
    p_payment_type, p_payment_account_id,
    'draft', p_notes, 'sale',
    v_user_id, v_currency, v_eff_rate, p_idempotency_key, p_branch_id,
    0
  ) RETURNING id INTO v_invoice_id;

  -- Pass 2: Insert items, deduct stock, and atomically handle Cross-Branch Fulfillment
  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, source_warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.source_warehouse_id, v_item.warehouse_id, v_warehouse_id);
    v_source_branch_id := NULL;

    IF v_target_wh_id IS NOT NULL THEN
      SELECT w.branch_id INTO v_source_branch_id
      FROM public.warehouses w
      WHERE w.id = v_target_wh_id AND w.company_id = v_company_id AND w.deleted_at IS NULL
      LIMIT 1;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'المستودع المحدد غير موجود أو لا يتبع لهذه المنشأة';
      END IF;
    END IF;

    SELECT p.name_ar, COALESCE(p.item_type, 'product'),
           COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), NULLIF(p.purchase_price, 0), 0)
    INTO v_product_name, v_item_type, v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id
     AND ps.warehouse_id = v_target_wh_id
     AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

    -- Concurrency lock & stock guard for Cross-Branch Fulfillment
    IF v_item_type <> 'service'
       AND v_source_branch_id IS NOT NULL
       AND p_branch_id IS NOT NULL
       AND v_source_branch_id <> p_branch_id THEN
      SELECT COALESCE(ps.quantity, 0) INTO v_avail_qty
      FROM public.product_stock ps
      WHERE ps.company_id = v_company_id
        AND ps.product_id = v_item.product_id
        AND ps.warehouse_id = v_target_wh_id
      FOR UPDATE;

      IF COALESCE(v_avail_qty, 0) < v_item.quantity THEN
        RAISE EXCEPTION 'الكمية المتوفرة (%) في مخزن الفرع الآخر غير كافية للصنف "%" (المطلوب: %)',
          COALESCE(v_avail_qty, 0), COALESCE(v_product_name, ''), v_item.quantity
          USING ERRCODE = '23514';
      END IF;
    END IF;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    IF v_item_type = 'service' THEN
      v_sale_cost := 0;
    ELSE
      v_net_unit_base := CASE
        WHEN v_item.quantity > 0 THEN ROUND((v_line_net / v_item.quantity) * v_eff_rate, 4)
        ELSE ROUND(COALESCE(v_item.unit_price, 0) * v_eff_rate, 4)
      END;
      v_sale_cost := COALESCE(v_sale_cost, 0);
      IF v_sale_cost <= 0 AND v_net_unit_base > 0 THEN
        v_sale_cost := ROUND(v_net_unit_base * 0.80, 4);
      END IF;
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id,
      source_warehouse_id, source_branch_id
    ) VALUES (
      v_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost,
      COALESCE(v_item.discount_amount, 0),
      v_line_tax,
      v_line_total, v_company_id,
      CASE WHEN v_source_branch_id IS DISTINCT FROM p_branch_id THEN v_target_wh_id ELSE NULL END,
      CASE WHEN v_source_branch_id IS DISTINCT FROM p_branch_id THEN v_source_branch_id ELSE NULL END
    ) RETURNING id INTO v_invoice_item_id;

    IF v_item_type <> 'service' THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_item.product_id, v_target_wh_id,
        -ABS(v_item.quantity), 'sales', 'sales_invoice', v_invoice_id,
        v_sale_cost,
        ROUND(ABS(v_item.quantity) * v_sale_cost, 4),
        v_user_id
      );

      -- Cross-Branch Fulfillment: post balanced per-branch 3300 <-> 1200 settlement JE & dispatch order
      IF v_source_branch_id IS NOT NULL
         AND p_branch_id IS NOT NULL
         AND v_source_branch_id <> p_branch_id THEN
        v_line_cost_total := ROUND(ABS(v_item.quantity) * v_sale_cost, 2);
        v_ibf_je_id := NULL;

        IF v_line_cost_total > 0 AND v_acc_1200 IS NOT NULL AND v_acc_3300 IS NOT NULL THEN
          PERFORM set_config('app.rpc_authorized', 'true', true);

          INSERT INTO public.journal_entries (
            company_id, branch_id, fiscal_year_id, entry_date,
            reference_type, reference_id, description, status, created_by
          ) VALUES (
            v_company_id, p_branch_id, v_fy_id, p_invoice_date,
            'interbranch_fulfillment', v_invoice_id,
            'تسوية تسليم بيني بالتكلفة — فاتورة ' || v_invoice_number || ' (' || COALESCE(v_product_name, '') || ')',
            'draft', v_user_id
          ) RETURNING id INTO v_ibf_je_id;

          INSERT INTO public.journal_entry_lines (
            journal_entry_id, account_id, company_id, branch_id,
            debit_amount, credit_amount, currency_code, exchange_rate, description
          ) VALUES
            -- Fulfilling branch (e.g., GN): Dr 3300 / Cr 1200
            (v_ibf_je_id, v_acc_3300, v_company_id, v_source_branch_id, v_line_cost_total, 0, 'SAR', 1, 'مطالبة بينية بالتكلفة مقابل تسليم بضاعة لفاتورة ' || v_invoice_number),
            (v_ibf_je_id, v_acc_1200, v_company_id, v_source_branch_id, 0, v_line_cost_total, 'SAR', 1, 'خروج مخزون بالتكلفة لتسليم بيني — فاتورة ' || v_invoice_number),
            -- Selling branch (e.g., B1): Dr 1200 / Cr 3300
            (v_ibf_je_id, v_acc_1200, v_company_id, p_branch_id, v_line_cost_total, 0, 'SAR', 1, 'استلام مخزون بالتكلفة من فرع آخر — فاتورة ' || v_invoice_number),
            (v_ibf_je_id, v_acc_3300, v_company_id, p_branch_id, 0, v_line_cost_total, 'SAR', 1, 'التزام بيني بالتكلفة لفرع التسليم — فاتورة ' || v_invoice_number);

          UPDATE public.journal_entries SET status = 'posted' WHERE id = v_ibf_je_id;
        END IF;

        INSERT INTO public.interbranch_fulfillment_orders (
          company_id, invoice_id, invoice_item_id,
          selling_branch_id, fulfilling_branch_id, fulfilling_warehouse_id,
          product_id, quantity, unit_cost, total_cost, status, transfer_je_id, created_by
        ) VALUES (
          v_company_id, v_invoice_id, v_invoice_item_id,
          p_branch_id, v_source_branch_id, v_target_wh_id,
          v_item.product_id, v_item.quantity, v_sale_cost, COALESCE(v_line_cost_total, 0),
          'pending_pickup', v_ibf_je_id, v_user_id
        );
      END IF;

      v_last_sale_price_base := ROUND(COALESCE(v_item.unit_price, 0) * v_eff_rate, 2);
      IF v_last_sale_price_base > 0 THEN
        UPDATE public.products
        SET sale_price = v_last_sale_price_base,
            updated_at = now()
        WHERE id = v_item.product_id
          AND company_id = v_company_id
          AND deleted_at IS NULL
          AND COALESCE(sale_price, 0) <= 0;
      END IF;
    END IF;
  END LOOP;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = v_base_tax,
      discount_amount          = v_base_discount,
      total_amount             = v_base_total,
      status                   = v_status,
      paid_amount              = v_actual_paid,
      advance_payment          = v_actual_paid
  WHERE id = v_invoice_id;

  RETURN v_invoice_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_sales_invoice_v2(uuid, date, date, jsonb, text, text, text, numeric, text, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_sales_invoice_v2(uuid, date, date, jsonb, text, text, text, numeric, text, uuid, uuid, numeric) TO authenticated, service_role;

-- 4) Upgrade void_invoice to reverse interbranch_fulfillment JEs & cancel dispatch orders
CREATE OR REPLACE FUNCTION public.void_invoice(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_invoice              RECORD;
  v_new_jes              uuid[];
  v_pay                  RECORD;
  v_void_ref             text;
  v_affected_payment_ids uuid[] := ARRAY[]::uuid[];
BEGIN
  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: %', p_invoice_id;
  END IF;

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = v_invoice.company_id
      AND ucr.role IN ('owner', 'admin', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF v_invoice.status = 'void' THEN
    RAISE EXCEPTION 'already_void: الفاتورة ملغية مسبقاً';
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF v_invoice.status = 'draft' THEN
    PERFORM set_config('app.voiding_invoice', 'true', true);
    UPDATE public.invoices SET status = 'void', updated_at = now() WHERE id = p_invoice_id;
    PERFORM set_config('app.voiding_invoice', 'false', true);
    PERFORM public.audit_write(
      'invoice_voided', 'invoices', p_invoice_id, v_invoice.company_id,
      jsonb_build_object('invoice_number', v_invoice.invoice_number, 'reversal_journal_count', 0)
    );
    RETURN jsonb_build_object('success', true, 'invoice_id', p_invoice_id, 'note', 'draft_cancelled');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_invoice.company_id
      AND CURRENT_DATE BETWEEN start_date AND end_date AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'fiscal_year_closed: لا يمكن إلغاء فاتورة في سنة مالية مغلقة';
  END IF;

  PERFORM public.fn_reverse_inventory_for_reference(
    p_invoice_id,
    ARRAY['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return'],
    'void_invoice'
  );

  v_new_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return', 'receipt_bond', 'payment_bond', 'interbranch_fulfillment'],
    'invoice_void',
    'عكس: ' || v_invoice.invoice_number || ' - ',
    auth.uid(), v_invoice.company_id
  );

  -- Cancel any linked inter-branch fulfillment orders so fulfilling branch stops dispatch
  UPDATE public.interbranch_fulfillment_orders
  SET status = 'cancelled',
      notes = COALESCE(notes || ' | ', '') || 'تم إلغاء الفاتورة',
      updated_at = now()
  WHERE invoice_id = p_invoice_id
    AND status <> 'cancelled';

  WITH released AS (
    UPDATE public.payment_allocations
    SET deleted_at = now(), updated_at = now()
    WHERE invoice_id = p_invoice_id AND deleted_at IS NULL
    RETURNING payment_id
  )
  SELECT COALESCE(array_agg(DISTINCT payment_id), ARRAY[]::uuid[])
  INTO v_affected_payment_ids
  FROM released;

  IF COALESCE(array_length(v_affected_payment_ids, 1), 0) > 0 THEN
    PERFORM set_config('app.voiding_payment', 'true', true);

    FOR v_pay IN
      SELECT DISTINCT p.id, p.payment_number, p.type
      FROM public.payments p
      WHERE p.id = ANY(v_affected_payment_ids)
        AND p.company_id = v_invoice.company_id
        AND p.deleted_at IS NULL
        AND p.status <> 'void'
        AND NOT EXISTS (
          SELECT 1
          FROM public.payment_allocations pa2
          WHERE pa2.payment_id = p.id
            AND pa2.deleted_at IS NULL
        )
    LOOP
      v_void_ref := CASE
        WHEN v_pay.type = 'receipt' THEN 'receipt_bond_void'
        WHEN v_pay.type = 'transfer' THEN 'transfer_bond_void'
        ELSE 'payment_bond_void'
      END;
      PERFORM public.fn_reverse_journal_entries(
        v_pay.id,
        ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher'],
        v_void_ref,
        'عكس سند مرتبط بالفاتورة: ' || COALESCE(v_pay.payment_number, '') || ' - ',
        auth.uid(),
        v_invoice.company_id
      );
      UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = v_pay.id;
    END LOOP;

    PERFORM set_config('app.voiding_payment', 'false', true);
  END IF;

  PERFORM set_config('app.voiding_invoice', 'true', true);
  UPDATE public.invoices
  SET status = 'void', paid_amount = 0, advance_payment = 0, updated_at = now()
  WHERE id = p_invoice_id;
  PERFORM set_config('app.voiding_invoice', 'false', true);

  PERFORM public.audit_write(
    'invoice_voided', 'invoices', p_invoice_id, v_invoice.company_id,
    jsonb_build_object('invoice_number', v_invoice.invoice_number, 'reversal_journal_count', coalesce(array_length(v_new_jes, 1), 0))
  );

  RETURN jsonb_build_object(
    'success', true, 'invoice_id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'reversal_journal_ids', v_new_jes
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.void_invoice(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_invoice(uuid) TO authenticated, service_role;

-- 5) Fast batch RPC: get available stock of products in OTHER branches' warehouses
CREATE OR REPLACE FUNCTION public.get_cross_branch_product_stock(
  p_company_id uuid,
  p_product_ids uuid[],
  p_exclude_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  product_id uuid,
  branch_id uuid,
  branch_name text,
  warehouse_id uuid,
  warehouse_name text,
  available_quantity numeric
)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  RETURN QUERY
  SELECT
    ps.product_id,
    w.branch_id,
    b.name_ar AS branch_name,
    w.id AS warehouse_id,
    w.name_ar AS warehouse_name,
    ps.quantity AS available_quantity
  FROM public.product_stock ps
  JOIN public.warehouses w ON w.id = ps.warehouse_id AND w.deleted_at IS NULL
  JOIN public.branches b ON b.id = w.branch_id AND b.deleted_at IS NULL
  WHERE ps.company_id = p_company_id
    AND ps.product_id = ANY(p_product_ids)
    AND ps.quantity > 0
    AND (p_exclude_branch_id IS NULL OR w.branch_id <> p_exclude_branch_id)
  ORDER BY ps.product_id, ps.quantity DESC;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_cross_branch_product_stock(uuid, uuid[], uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cross_branch_product_stock(uuid, uuid[], uuid) TO authenticated, service_role;

-- 6) RPC: update dispatch/delivery status of an inter-branch fulfillment order
CREATE OR REPLACE FUNCTION public.update_interbranch_fulfillment_status(
  p_order_id uuid,
  p_status text,
  p_notes text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_order RECORD;
BEGIN
  IF p_status NOT IN ('dispatched', 'delivered') THEN
    RAISE EXCEPTION 'حالة التسليم غير صالحة (%)' , p_status USING ERRCODE = '23514';
  END IF;

  SELECT * INTO v_order
  FROM public.interbranch_fulfillment_orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'أمر التسليم البيني غير موجود';
  END IF;

  PERFORM public.fn_assert_company_access(v_order.company_id);

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'لا يمكن تحديث أمر تسليم ملغي';
  END IF;

  UPDATE public.interbranch_fulfillment_orders
  SET status = p_status,
      dispatched_by = auth.uid(),
      dispatched_at = now(),
      notes = COALESCE(NULLIF(TRIM(p_notes), ''), notes),
      updated_at = now()
  WHERE id = p_order_id;

  RETURN jsonb_build_object('success', true, 'order_id', p_order_id, 'status', p_status);
END;
$function$;

REVOKE ALL ON FUNCTION public.update_interbranch_fulfillment_status(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_interbranch_fulfillment_status(uuid, text, text) TO authenticated, service_role;
