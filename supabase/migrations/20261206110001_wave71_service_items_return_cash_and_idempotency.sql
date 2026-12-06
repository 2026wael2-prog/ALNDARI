-- ============================================================================
-- Wave 71: Forensic Audit Safe Remediation (P1-P2)
--   1. True Service Items (item_type = 'service'): zero stock movement, zero COGS
--      in commit_sales_invoice_v2, process_sales_return, commit_purchase_invoice,
--      and commit_purchase_return + idempotent operational service catalog items
--      for cash advances / non-inventory services.
--   2. Cash Sales Return Parity (AUD-008): process_sales_return sets paid_amount
--      = total_amount and status = 'paid' when payment_method = 'cash'.
--   3. Mandatory Idempotency Keys (AUD-009): add p_idempotency_key DEFAULT NULL
--      to process_sales_return, commit_purchase_invoice, and commit_purchase_return
--      (explicitly dropping prior signatures — Zero SQL Overloads).
--   4. Explicit REVOKE FROM PUBLIC, anon + GRANT TO authenticated, service_role.
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

-- 1. Seed standard operational service items (item_type = 'service', zero inventory)
INSERT INTO public.products (
  company_id, sku, name_ar, item_type,
  cost_price, purchase_price, sale_price, min_stock_level, status
)
SELECT c.id, v.sku, v.name_ar, 'service', 0, 0, 0, 0, 'active'
FROM public.companies c
CROSS JOIN (
  VALUES
    ('SRV-CASH-ADV',  'نقد سلف / عهدة بيد (خدمة بدون مخزون)'),
    ('SRV-CASH-HAND', 'مبلغ نقدي مسلّم / مصروف مسترد (خدمة بدون مخزون)'),
    ('SRV-GENERAL',   'خدمة عامة / أجور يد (بدون رصيد مخزني)')
) AS v(sku, name_ar)
WHERE c.is_active = true
  AND NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.company_id = c.id
      AND p.deleted_at IS NULL
      AND (UPPER(TRIM(p.sku)) = v.sku OR LOWER(TRIM(p.name_ar)) = LOWER(v.name_ar))
  );

-- 2. commit_sales_invoice_v2: skip stock deduction & COGS for item_type = 'service'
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

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_company_id
      AND p_invoice_date BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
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

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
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

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);

    SELECT COALESCE(p.item_type, 'product'),
           COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), NULLIF(p.purchase_price, 0), 0)
    INTO v_item_type, v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id
     AND ps.warehouse_id = v_target_wh_id
     AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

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
      discount_amount, tax_amount, total, company_id
    ) VALUES (
      v_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost,
      COALESCE(v_item.discount_amount, 0),
      v_line_tax,
      v_line_total, v_company_id
    );

    -- Service items have NO inventory balance and MUST NOT deduct warehouse stock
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

EXCEPTION WHEN OTHERS THEN
  RAISE;
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_sales_invoice_v2(uuid, date, date, jsonb, text, text, text, numeric, text, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_sales_invoice_v2(uuid, date, date, jsonb, text, text, text, numeric, text, uuid, uuid, numeric) TO authenticated, service_role;

-- 3. process_sales_return: drop 12-arg, recreate 13-arg with p_idempotency_key + cash paid_amount/status + service item guard
DROP FUNCTION IF EXISTS public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid);

CREATE OR REPLACE FUNCTION public.process_sales_return(
  p_invoice_id uuid,
  p_party_id uuid DEFAULT NULL::uuid,
  p_payment_method text DEFAULT 'cash'::text,
  p_items jsonb DEFAULT '[]'::jsonb,
  p_return_reason text DEFAULT ''::text,
  p_status text DEFAULT 'posted'::text,
  p_notes text DEFAULT ''::text,
  p_issue_date date DEFAULT CURRENT_DATE,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_company_id uuid DEFAULT NULL::uuid,
  p_user_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_return_invoice_id  UUID;
  v_existing_inv       RECORD;
  v_invoice_number     TEXT;
  v_branch_id          UUID;
  v_orig_currency      TEXT;
  v_orig_rate          NUMERIC;
  v_effective_currency TEXT;
  v_effective_rate     NUMERIC;
  v_doc_subtotal       NUMERIC := 0;
  v_doc_total          NUMERIC := 0;
  v_base_subtotal      NUMERIC := 0;
  v_base_total         NUMERIC := 0;
  v_warehouse_id       UUID;
  v_item               RECORD;
  v_agg_item           RECORD;
  v_catalog_sale       NUMERIC;
  v_catalog_cost       NUMERIC;
  v_orig_cost          NUMERIC;
  v_item_cost          NUMERIC;
  v_item_type          TEXT;
  v_prod_name          TEXT;
  v_unit_sar           NUMERIC;
  v_orig_qty           NUMERIC;
  v_prev_returned      NUMERIC;
  v_effective_company  UUID;
  v_effective_user     UUID;
  v_effective_party    UUID := p_party_id;
  v_is_cash            BOOLEAN;
  v_final_status       TEXT;
  v_final_paid         NUMERIC;
BEGIN
  v_effective_user := COALESCE(auth.uid(), p_user_id);
  v_effective_company := p_company_id;

  IF v_effective_company IS NULL AND p_invoice_id IS NOT NULL THEN
    SELECT company_id INTO v_effective_company FROM public.invoices WHERE id = p_invoice_id;
  END IF;

  IF v_effective_company IS NULL THEN
    RAISE EXCEPTION 'معرف المنشأة (company_id) مفقود';
  END IF;

  PERFORM public.fn_assert_company_access(v_effective_company);

  IF p_idempotency_key IS NOT NULL AND TRIM(p_idempotency_key) <> '' THEN
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code, exchange_rate, branch_id
    INTO v_existing_inv
    FROM public.invoices
    WHERE company_id = v_effective_company AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'success',               true,
        'id',                    v_existing_inv.id,
        'return_invoice_id',     v_existing_inv.id,
        'invoice_number',        v_existing_inv.invoice_number,
        'total_amount',          v_existing_inv.total_amount,
        'total_document_amount', v_existing_inv.total_document_amount,
        'currency_code',         v_existing_inv.currency_code,
        'exchange_rate',         v_existing_inv.exchange_rate,
        'branch_id',             v_existing_inv.branch_id,
        'idempotent',            true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا توجد أصناف في مرتجع المبيعات';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_effective_company
      AND p_issue_date BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'التاريخ يقع خارج سنة مالية مفتوحة';
  END IF;

  IF p_invoice_id IS NOT NULL THEN
    SELECT branch_id, currency_code, exchange_rate, COALESCE(party_id, v_effective_party)
    INTO v_branch_id, v_orig_currency, v_orig_rate, v_effective_party
    FROM public.invoices
    WHERE id = p_invoice_id AND company_id = v_effective_company AND deleted_at IS NULL;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الفاتورة الأصلية المرجعية غير موجودة أو لا تنتمي لهذه المنشأة';
    END IF;

    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, v_branch_id);
    v_effective_currency := UPPER(TRIM(COALESCE(v_orig_currency, p_currency_code, 'SAR')));
    v_effective_rate     := COALESCE(v_orig_rate, p_exchange_rate, 1);
  ELSE
    v_effective_currency := UPPER(TRIM(COALESCE(p_currency_code, 'SAR')));
    v_effective_rate     := COALESCE(p_exchange_rate, 1);
  END IF;

  IF v_effective_currency = 'SAR' THEN
    v_effective_rate := 1;
  ELSIF v_effective_currency = 'YER' THEN
    IF COALESCE(v_effective_rate, 0) <= 0 OR v_effective_rate = 1 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني للمرتجع غير صالح (%)', v_effective_rate;
    END IF;
    IF v_effective_rate > 1 THEN
      v_effective_rate := ROUND(1.0 / v_effective_rate, 6);
    END IF;
    IF v_effective_rate < 0.0001 OR v_effective_rate > 0.02 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني للمرتجع خارج النطاق المنطقي (%)', v_effective_rate;
    END IF;
  ELSIF COALESCE(v_effective_rate, 0) <= 0 THEN
    RAISE EXCEPTION 'سعر الصرف للمرتجع يجب أن يكون أكبر من صفر';
  END IF;

  SELECT id INTO v_warehouse_id
  FROM public.warehouses
  WHERE company_id = v_effective_company AND (v_branch_id IS NULL OR branch_id = v_branch_id) AND deleted_at IS NULL
  ORDER BY is_primary DESC, created_at ASC
  LIMIT 1;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id
    FROM public.warehouses
    WHERE company_id = v_effective_company AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC
    LIMIT 1;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || v_effective_company::text || ':sale_return'));
  v_invoice_number := public.generate_invoice_number(v_effective_company, 'sale_return', v_branch_id);

  IF p_invoice_id IS NOT NULL THEN
    FOR v_agg_item IN
      SELECT product_id, SUM(COALESCE(quantity, 0)) AS req_qty
      FROM jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
      WHERE product_id IS NOT NULL
      GROUP BY product_id
    LOOP
      SELECT COALESCE(SUM(ii.quantity), 0) INTO v_orig_qty
      FROM public.invoice_items ii
      WHERE ii.invoice_id = p_invoice_id AND ii.product_id = v_agg_item.product_id;

      SELECT name_ar INTO v_prod_name
      FROM public.products
      WHERE id = v_agg_item.product_id AND company_id = v_effective_company;

      IF v_orig_qty <= 0 THEN
        RAISE EXCEPTION 'الصنف "%" غير موجود ضمن بنود الفاتورة الأصلية المرجعية',
          COALESCE(v_prod_name, v_agg_item.product_id::text);
      END IF;

      SELECT COALESCE(SUM(ret_ii.quantity), 0) INTO v_prev_returned
      FROM public.invoices ret_inv
      JOIN public.invoice_items ret_ii ON ret_ii.invoice_id = ret_inv.id
      WHERE ret_inv.reference_invoice_id = p_invoice_id
        AND ret_inv.type IN ('sale_return', 'return_sale')
        AND ret_inv.status <> 'void'
        AND ret_inv.deleted_at IS NULL
        AND ret_ii.product_id = v_agg_item.product_id;

      IF (v_agg_item.req_qty + v_prev_returned) > v_orig_qty THEN
        RAISE EXCEPTION 'إجمالي كمية الإرجاع المطلوبة (%) تتجاوز الكمية المتبقية القابلة للإرجاع (%) للصنف "%"',
          v_agg_item.req_qty, GREATEST(0, v_orig_qty - v_prev_returned), COALESCE(v_prod_name, v_agg_item.product_id::text);
      END IF;
    END LOOP;
  END IF;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'كمية الإرجاع يجب أن تكون أكبر من صفر';
    END IF;

    IF COALESCE(v_item.unit_price, 0) < 0 THEN
      RAISE EXCEPTION 'سعر بند الإرجاع لا يمكن أن يكون سالباً';
    END IF;

    IF v_item.product_id IS NOT NULL THEN
      SELECT sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0), name_ar, COALESCE(item_type, 'product')
      INTO v_catalog_sale, v_catalog_cost, v_prod_name, v_item_type
      FROM public.products
      WHERE id = v_item.product_id AND company_id = v_effective_company;

      IF FOUND AND v_item_type <> 'service' AND COALESCE(v_catalog_sale, 0) >= 10 THEN
        v_unit_sar := v_item.unit_price * v_effective_rate;
        IF v_effective_currency = 'SAR' AND (v_item.unit_price / v_catalog_sale) > 40 THEN
          RAISE EXCEPTION 'السعر المدخل (%) مرتفع جداً مقارنة بكتالوج الصنف (%). تأكد من اختيار العملة المناسبة (YER vs SAR).',
            v_item.unit_price, v_catalog_sale;
        END IF;
        IF v_effective_currency = 'YER' AND v_unit_sar <= (v_catalog_sale / 20.0) THEN
          RAISE EXCEPTION 'السعر المدخل بالريال اليمني (% ≈ % ر.س) منخفض جداً مقارنة بسعر الصنف الأساسي (% ر.س). تأكد من إدخال السعر بالريال اليمني.',
            v_item.unit_price, ROUND(v_unit_sar, 2), v_catalog_sale;
        END IF;
      END IF;
    END IF;

    v_doc_subtotal := v_doc_subtotal + ROUND(v_item.quantity * v_item.unit_price, 2);
  END LOOP;

  v_doc_total     := v_doc_subtotal;
  v_base_total    := ROUND(v_doc_total * v_effective_rate, 2);
  v_base_subtotal := v_base_total;

  INSERT INTO public.invoices (
    company_id, invoice_number, type, status, party_id,
    issue_date, due_date,
    subtotal_document_amount, total_document_amount,
    total_amount, subtotal, tax_amount, discount_amount,
    notes, payment_method, currency_code, exchange_rate,
    reference_invoice_id, return_reason, branch_id, created_by, idempotency_key
  ) VALUES (
    v_effective_company, v_invoice_number, 'sale_return', 'draft', v_effective_party,
    p_issue_date, p_issue_date,
    0, 0,
    0, 0, 0, 0,
    p_notes, p_payment_method, v_effective_currency, v_effective_rate,
    p_invoice_id, p_return_reason, v_branch_id, v_effective_user, NULLIF(TRIM(COALESCE(p_idempotency_key, '')), '')
  ) RETURNING id INTO v_return_invoice_id;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
  LOOP
    v_orig_cost    := NULL;
    v_catalog_cost := NULL;
    v_prod_name    := NULL;
    v_item_type    := 'product';

    IF v_item.product_id IS NOT NULL THEN
      IF p_invoice_id IS NOT NULL THEN
        SELECT NULLIF(ii.cost_price, 0) INTO v_orig_cost
        FROM public.invoice_items ii
        WHERE ii.invoice_id = p_invoice_id AND ii.product_id = v_item.product_id
        LIMIT 1;
      END IF;

      SELECT p.name_ar, COALESCE(p.item_type, 'product'),
             COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), NULLIF(p.purchase_price, 0), 0)
      INTO v_prod_name, v_item_type, v_catalog_cost
      FROM public.products p
      LEFT JOIN public.product_stock ps
        ON ps.product_id = p.id AND ps.warehouse_id = v_warehouse_id AND ps.company_id = v_effective_company
      WHERE p.id = v_item.product_id AND p.company_id = v_effective_company;
    END IF;

    IF v_item_type = 'service' THEN
      v_item_cost := 0;
    ELSE
      v_item_cost := COALESCE(v_orig_cost, NULLIF(v_item.cost_price, 0), NULLIF(v_catalog_cost, 0), 0);
      IF v_item_cost <= 0 AND COALESCE(v_item.unit_price, 0) > 0 THEN
        v_item_cost := ROUND(v_item.unit_price * v_effective_rate * 0.80, 4);
      END IF;
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, description, quantity,
      unit_price, total, cost_price, tax_amount, company_id
    ) VALUES (
      v_return_invoice_id,
      v_item.product_id,
      COALESCE(NULLIF(BTRIM(COALESCE(v_item.name, '')), ''), v_prod_name, ''),
      v_item.quantity,
      v_item.unit_price,
      ROUND(v_item.quantity * v_item.unit_price, 2),
      v_item_cost,
      0,
      v_effective_company
    );

    IF p_status = 'posted' AND v_item_type <> 'service' AND v_item.product_id IS NOT NULL AND v_warehouse_id IS NOT NULL THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        v_effective_company, v_item.product_id, v_warehouse_id, ABS(v_item.quantity),
        'sales_return', 'invoice', v_return_invoice_id, v_effective_user,
        v_item_cost, ROUND(ABS(v_item.quantity) * v_item_cost, 4)
      );
    END IF;
  END LOOP;

  v_is_cash := LOWER(COALESCE(p_payment_method, 'cash')) <> 'credit';
  IF p_status = 'posted' THEN
    IF v_is_cash THEN
      v_final_status := 'paid';
      v_final_paid   := v_base_total;
    ELSE
      v_final_status := 'posted';
      v_final_paid   := 0;
    END IF;
  ELSE
    v_final_status := 'draft';
    v_final_paid   := 0;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      total_amount             = v_base_total,
      paid_amount              = v_final_paid,
      advance_payment          = v_final_paid,
      status                   = v_final_status
  WHERE id = v_return_invoice_id;

  IF p_status = 'posted' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.journal_entries
      WHERE reference_id = v_return_invoice_id
        AND reference_type = 'sales_return'
        AND deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'فشل الترحيل المحاسبي التلقائي لمرتجع المبيعات % - لم يُنشأ أي قيد',
        v_invoice_number;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'success',               true,
    'id',                    v_return_invoice_id,
    'return_invoice_id',     v_return_invoice_id,
    'invoice_number',        v_invoice_number,
    'total_amount',          v_base_total,
    'total_document_amount', v_doc_total,
    'currency_code',         v_effective_currency,
    'exchange_rate',         v_effective_rate,
    'branch_id',             v_branch_id
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_sales_return(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid, text) TO authenticated, service_role;

-- 4. commit_purchase_invoice: drop 14-arg, recreate 15-arg with p_idempotency_key + service item guard
DROP FUNCTION IF EXISTS public.commit_purchase_invoice(uuid, uuid, uuid, jsonb, numeric, text, date, text, uuid, text, text, uuid, date, numeric);

CREATE OR REPLACE FUNCTION public.commit_purchase_invoice(
  p_company_id uuid,
  p_user_id uuid,
  p_supplier_id uuid,
  p_items jsonb,
  p_exchange_rate numeric DEFAULT 1.0,
  p_currency text DEFAULT 'SAR'::text,
  p_issue_date date DEFAULT CURRENT_DATE,
  p_payment_method text DEFAULT 'credit'::text,
  p_payment_account_id uuid DEFAULT NULL::uuid,
  p_notes text DEFAULT NULL::text,
  p_invoice_number text DEFAULT NULL::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_due_date date DEFAULT NULL::date,
  p_paid_amount numeric DEFAULT 0,
  p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid                  uuid := auth.uid();
  v_invoice_id           uuid;
  v_existing_inv         record;
  v_gen_number           text;
  v_currency             text;
  v_eff_rate             numeric;
  v_doc_subtotal         numeric(18,2) := 0;
  v_doc_tax              numeric(18,2) := 0;
  v_doc_discount         numeric(18,2) := 0;
  v_doc_total            numeric(18,2) := 0;
  v_base_subtotal        numeric(18,2) := 0;
  v_base_tax             numeric(18,2) := 0;
  v_base_discount        numeric(18,2) := 0;
  v_base_total           numeric(18,2) := 0;
  v_item                 jsonb;
  v_product              record;
  v_primary_wh_id        uuid;
  v_item_wh_id           uuid;
  v_journal_id           uuid;
  v_qty                  numeric;
  v_unit_cost            numeric;
  v_unit_cost_base       numeric;
  v_item_tax             numeric;
  v_item_discount        numeric;
  v_line_total           numeric;
  v_actual_paid          numeric;
  v_status               text;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_uid IS NULL OR NOT EXISTS (
    SELECT 1 FROM user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF p_idempotency_key IS NOT NULL AND TRIM(p_idempotency_key) <> '' THEN
    SELECT id, invoice_number, total_amount, total_document_amount, tax_amount, currency_code, exchange_rate, status
    INTO v_existing_inv
    FROM public.invoices
    WHERE company_id = p_company_id AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id',                    v_existing_inv.id,
        'invoice_number',        v_existing_inv.invoice_number,
        'total_amount',          v_existing_inv.total_amount,
        'total_document_amount', v_existing_inv.total_document_amount,
        'tax_amount',            v_existing_inv.tax_amount,
        'currency',              v_existing_inv.currency_code,
        'exchange_rate',         v_existing_inv.exchange_rate,
        'status',                v_existing_inv.status,
        'idempotent',            true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي فاتورة المشتريات على صنف واحد على الأقل';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM fiscal_years
    WHERE company_id = p_company_id
      AND p_issue_date BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني غير صالح (%)' , p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'سعر الصرف يجب أن يكون أكبر من صفر';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  IF p_branch_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM branches WHERE id = p_branch_id AND company_id = p_company_id) THEN
      RAISE EXCEPTION 'الفرع المحدد لا ينتمي للشركة';
    END IF;
  END IF;

  IF p_supplier_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM parties WHERE id = p_supplier_id AND company_id = p_company_id) THEN
      RAISE EXCEPTION 'المورد المحدد لا ينتمي للشركة';
    END IF;
  END IF;

  SELECT id INTO v_primary_wh_id FROM warehouses
  WHERE company_id=p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND is_primary=true AND deleted_at IS NULL LIMIT 1;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
    WHERE company_id=p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
    WHERE company_id=p_company_id AND deleted_at IS NULL ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع مُعرَّف للشركة/الفرع';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM accounts WHERE company_id=p_company_id AND code='2100') THEN
    RAISE EXCEPTION 'حساب الدائنين (2100) غير موجود';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM accounts WHERE company_id=p_company_id AND code='1200') THEN
    RAISE EXCEPTION 'حساب المخزون (1200) غير موجود';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || p_company_id::text || ':purchase'));

  v_gen_number := CASE
    WHEN p_invoice_number IS NOT NULL AND TRIM(p_invoice_number) != ''
    THEN p_invoice_number
    ELSE generate_invoice_number(p_company_id, 'purchase', p_branch_id)
  END;

  INSERT INTO invoices(
    company_id, branch_id, party_id, invoice_number, type, status,
    issue_date, due_date, notes, created_by, currency_code, exchange_rate,
    payment_method, payment_account_id,
    subtotal_document_amount, total_document_amount,
    subtotal, tax_amount, discount_amount, total_amount, paid_amount, advance_payment,
    idempotency_key
  ) VALUES (
    p_company_id, p_branch_id, p_supplier_id, v_gen_number, 'purchase', 'draft',
    p_issue_date, p_due_date, p_notes, v_uid, v_currency, v_eff_rate,
    p_payment_method, p_payment_account_id,
    0, 0,
    0, 0, 0, 0, 0, 0,
    NULLIF(TRIM(COALESCE(p_idempotency_key, '')), '')
  ) RETURNING id INTO v_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM products
    WHERE id=(v_item->>'product_id')::uuid AND company_id=p_company_id AND deleted_at IS NULL;
    IF v_product IS NULL THEN
      RAISE EXCEPTION 'المنتج غير موجود: %', v_item->>'product_id';
    END IF;

    v_item_wh_id := NULLIF(BTRIM(COALESCE(v_item->>'warehouse_id', '')), '')::uuid;
    IF v_item_wh_id IS NOT NULL THEN
      IF NOT EXISTS (SELECT 1 FROM warehouses WHERE id = v_item_wh_id AND company_id = p_company_id AND deleted_at IS NULL) THEN
        v_item_wh_id := v_primary_wh_id;
      END IF;
    ELSE
      v_item_wh_id := v_primary_wh_id;
    END IF;

    v_qty           := COALESCE((v_item->>'quantity')::numeric, 0);
    v_unit_cost     := COALESCE((v_item->>'unit_cost')::numeric, (v_item->>'unit_price')::numeric, v_product.purchase_price, 0);
    v_item_tax      := COALESCE((v_item->>'tax_amount')::numeric, 0);
    v_item_discount := COALESCE((v_item->>'discount_amount')::numeric, (v_item->>'discount')::numeric, 0);
    v_line_total    := ROUND((v_qty * v_unit_cost) - v_item_discount + v_item_tax, 2);

    IF v_qty <= 0 THEN RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر'; END IF;

    v_unit_cost_base := ROUND(v_unit_cost * v_eff_rate, 4);

    INSERT INTO invoice_items(
      invoice_id, product_id, description, quantity,
      unit_price, cost_price, discount_amount, tax_amount,
      tax_rate_id, total, company_id
    ) VALUES (
      v_invoice_id, v_product.id, v_product.name_ar, v_qty,
      v_unit_cost, v_unit_cost_base, v_item_discount, v_item_tax,
      NULLIF(v_item->>'tax_rate_id','')::uuid,
      v_line_total, p_company_id
    );

    IF COALESCE(v_product.item_type, 'product') <> 'service' THEN
      INSERT INTO inventory_transactions(
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        p_company_id, v_product.id, v_item_wh_id, v_qty,
        'purchase', 'invoice', v_invoice_id, v_uid,
        v_unit_cost_base, ROUND(v_qty * v_unit_cost_base, 4)
      );
    END IF;

    v_doc_subtotal := v_doc_subtotal + ROUND((v_qty * v_unit_cost) - v_item_discount, 2);
    v_doc_discount := v_doc_discount + v_item_discount;
    v_doc_tax      := v_doc_tax + v_item_tax;
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  IF COALESCE(p_payment_method,'credit') <> 'credit' THEN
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

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = v_base_tax,
      discount_amount          = v_base_discount,
      total_amount             = v_base_total,
      paid_amount              = v_actual_paid,
      advance_payment          = v_actual_paid,
      status                   = v_status
  WHERE id = v_invoice_id;

  SELECT je.id INTO v_journal_id
  FROM journal_entries je
  WHERE je.reference_id = v_invoice_id
    AND je.reference_type = 'purchase_invoice'
    AND je.deleted_at IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    RAISE EXCEPTION 'فشل الترحيل المحاسبي التلقائي لفاتورة الشراء % - لم يُنشأ أي قيد', v_gen_number;
  END IF;

  RETURN jsonb_build_object(
    'id',                    v_invoice_id,
    'invoice_number',        v_gen_number,
    'total_amount',          v_base_total,
    'total_document_amount', v_doc_total,
    'tax_amount',            v_base_tax,
    'currency',              v_currency,
    'exchange_rate',         v_eff_rate,
    'status',                v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_purchase_invoice(uuid, uuid, uuid, jsonb, numeric, text, date, text, uuid, text, text, uuid, date, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_purchase_invoice(uuid, uuid, uuid, jsonb, numeric, text, date, text, uuid, text, text, uuid, date, numeric, text) TO authenticated, service_role;

-- 5. commit_purchase_return: drop legacy 10-arg & 12-arg signatures, recreate 11-arg with p_idempotency_key + service item guard
DROP FUNCTION IF EXISTS public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid);
DROP FUNCTION IF EXISTS public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date);

CREATE OR REPLACE FUNCTION public.commit_purchase_return(
  p_company_id uuid,
  p_user_id uuid,
  p_supplier_id uuid,
  p_items jsonb,
  p_notes text,
  p_currency text,
  p_exchange_rate numeric,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_return_reason text DEFAULT NULL::text,
  p_reference_invoice_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid                  uuid := COALESCE(auth.uid(), p_user_id);
  v_invoice_id           uuid;
  v_existing_inv         record;
  v_invoice_number       text;
  v_journal_id           uuid;
  v_currency             text;
  v_eff_rate             numeric;
  v_doc_subtotal         numeric(18,2) := 0;
  v_doc_total            numeric(18,2) := 0;
  v_base_subtotal        numeric(18,2) := 0;
  v_base_total           numeric(18,2) := 0;
  v_payable_account_id   uuid;
  v_inventory_account_id uuid;
  v_primary_wh_id        uuid;
  v_item_wh_id           uuid;
  v_item                 jsonb;
  v_product              RECORD;
  v_avail_qty            numeric;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  PERFORM public.fn_assert_company_access(p_company_id);

  IF p_idempotency_key IS NOT NULL AND TRIM(p_idempotency_key) <> '' THEN
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code, status
    INTO v_existing_inv
    FROM public.invoices
    WHERE company_id = p_company_id AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id',                    v_existing_inv.id,
        'invoice_number',        v_existing_inv.invoice_number,
        'total_base',            v_existing_inv.total_amount,
        'total_document_amount', v_existing_inv.total_document_amount,
        'currency',              v_existing_inv.currency_code,
        'status',                v_existing_inv.status,
        'idempotent',            true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا توجد أصناف في مرتجع المشتريات';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = p_company_id
      AND CURRENT_DATE BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'التاريخ يقع خارج سنة مالية مفتوحة';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني غير صالح (%)' , p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'سعر الصرف يجب أن يكون أكبر من صفر';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  SELECT id INTO v_payable_account_id FROM accounts
    WHERE company_id = p_company_id AND code = '2100' AND deleted_at IS NULL;
  IF v_payable_account_id IS NULL THEN
    RAISE EXCEPTION 'حساب ذمم الموردين (2100) غير موجود';
  END IF;

  SELECT id INTO v_inventory_account_id FROM accounts
    WHERE company_id = p_company_id AND code = '1200' AND deleted_at IS NULL;
  IF v_inventory_account_id IS NULL THEN
    RAISE EXCEPTION 'حساب المخزون (1200) غير موجود';
  END IF;

  IF p_branch_id IS NOT NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
      WHERE company_id = p_company_id AND branch_id = p_branch_id AND deleted_at IS NULL
      ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
      WHERE company_id = p_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
      WHERE company_id = p_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع متاح لخصم مرتجع المشتريات';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || p_company_id::text || ':purchase_return'));

  SELECT COALESCE(prefix, 'PRET-') || LPAD((COALESCE(current_number, 0) + 1)::text, 5, '0')
    INTO v_invoice_number
  FROM numbering_sequences
  WHERE company_id = p_company_id AND document_type = 'purchase_return';

  IF v_invoice_number IS NULL THEN
    v_invoice_number := public.generate_invoice_number(p_company_id, 'purchase_return', p_branch_id);
  ELSE
    UPDATE numbering_sequences
      SET current_number = current_number + 1, updated_at = NOW()
      WHERE company_id = p_company_id AND document_type = 'purchase_return';
  END IF;

  INSERT INTO invoices(
    company_id, branch_id, type, invoice_number, party_id,
    issue_date, notes, status, currency_code, exchange_rate,
    subtotal_document_amount, total_document_amount,
    subtotal, tax_amount, total_amount, created_by, return_reason,
    reference_invoice_id, idempotency_key
  ) VALUES (
    p_company_id, p_branch_id, 'purchase_return', v_invoice_number, p_supplier_id,
    CURRENT_DATE, p_notes, 'draft', v_currency, v_eff_rate,
    0, 0,
    0, 0, 0, v_uid, p_return_reason,
    p_reference_invoice_id, NULLIF(TRIM(COALESCE(p_idempotency_key, '')), '')
  ) RETURNING id INTO v_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM products
      WHERE id = (v_item->>'product_id')::uuid
        AND company_id = p_company_id AND deleted_at IS NULL;
    IF v_product IS NULL THEN
      RAISE EXCEPTION 'المنتج غير موجود: %', v_item->>'product_id';
    END IF;

    v_item_wh_id := NULLIF(BTRIM(COALESCE(v_item->>'warehouse_id', '')), '')::uuid;
    IF v_item_wh_id IS NOT NULL THEN
      IF NOT EXISTS (SELECT 1 FROM warehouses WHERE id = v_item_wh_id AND company_id = p_company_id AND deleted_at IS NULL) THEN
        v_item_wh_id := v_primary_wh_id;
      END IF;
    ELSE
      v_item_wh_id := v_primary_wh_id;
    END IF;

    DECLARE
      v_qty            numeric := (v_item->>'quantity')::numeric;
      v_unit_cost      numeric := COALESCE((v_item->>'unit_cost')::numeric, v_product.purchase_price, 0);
      v_unit_cost_base numeric := ROUND(v_unit_cost * v_eff_rate, 4);
      v_discount       numeric := COALESCE((v_item->>'discount_amount')::numeric, (v_item->>'discount')::numeric, 0);
      v_line_sub       numeric := ROUND((v_qty * v_unit_cost) - v_discount, 2);
      v_is_service     boolean := COALESCE(v_product.item_type, 'product') = 'service';
    BEGIN
      IF v_qty <= 0 THEN RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر'; END IF;

      IF NOT v_is_service THEN
        SELECT COALESCE(ps.quantity, 0) INTO v_avail_qty
        FROM public.product_stock ps
        WHERE ps.product_id = v_product.id AND ps.warehouse_id = v_item_wh_id
        FOR UPDATE;

        IF COALESCE(v_avail_qty, 0) < v_qty THEN
          RAISE EXCEPTION 'الكمية المتوفرة في المستودع (%) غير كافية لإرجاع (%) من المنتج "%"',
            COALESCE(v_avail_qty, 0), v_qty, v_product.name_ar;
        END IF;
      END IF;

      IF p_reference_invoice_id IS NOT NULL THEN
        DECLARE
          v_orig_qty numeric := 0;
          v_prev_returned numeric := 0;
        BEGIN
          SELECT COALESCE(SUM(ii.quantity), 0) INTO v_orig_qty
          FROM public.invoice_items ii
          WHERE ii.invoice_id = p_reference_invoice_id AND ii.product_id = v_product.id;

          IF v_orig_qty > 0 THEN
            SELECT COALESCE(SUM(ret_ii.quantity), 0) INTO v_prev_returned
            FROM public.invoices ret_inv
            JOIN public.invoice_items ret_ii ON ret_ii.invoice_id = ret_inv.id
            WHERE ret_inv.reference_invoice_id = p_reference_invoice_id
              AND ret_inv.type = 'purchase_return'
              AND ret_inv.status <> 'void'
              AND ret_inv.deleted_at IS NULL
              AND ret_ii.product_id = v_product.id;

            IF (v_qty + v_prev_returned) > v_orig_qty THEN
              RAISE EXCEPTION 'كمية الإرجاع المطلوبة (%) تتجاوز الكمية المتبقية القابلة للإرجاع (%) للمنتج "%"',
                v_qty, GREATEST(0, v_orig_qty - v_prev_returned), v_product.name_ar;
            END IF;
          END IF;
        END;
      END IF;

      INSERT INTO invoice_items(
        invoice_id, product_id, description, quantity,
        unit_price, cost_price, discount_amount, tax_amount, total, company_id
      ) VALUES (
        v_invoice_id, v_product.id, v_product.name_ar, v_qty,
        v_unit_cost, v_unit_cost_base, v_discount, 0, v_line_sub, p_company_id
      );

      IF NOT v_is_service THEN
        INSERT INTO inventory_transactions(
          company_id, product_id, warehouse_id, quantity,
          transaction_type, reference_type, reference_id, created_by,
          unit_cost, total_cost
        ) VALUES (
          p_company_id, v_product.id, v_item_wh_id, v_qty,
          'purchase_return', 'invoice', v_invoice_id, v_uid,
          v_unit_cost_base, ROUND(v_qty * v_unit_cost_base, 4)
        );
      END IF;

      v_doc_subtotal := v_doc_subtotal + v_line_sub;
    END;
  END LOOP;

  v_doc_total     := v_doc_subtotal;
  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_subtotal := v_base_total;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO journal_entries(
    company_id, branch_id, entry_date, description, reference_type, reference_id, status, created_by
  ) VALUES (
    p_company_id, p_branch_id, CURRENT_DATE, 'مرتجع مشتريات ' || v_invoice_number,
    'purchase_return', v_invoice_id, 'draft', v_uid
  ) RETURNING id INTO v_journal_id;

  INSERT INTO journal_entry_lines(
    journal_entry_id, account_id, party_id, debit_amount, credit_amount,
    description, currency_code, exchange_rate, foreign_amount, company_id, branch_id
  ) VALUES
    (v_journal_id, v_payable_account_id, p_supplier_id, v_base_total, 0,
     'تخفيض ذمم المورد - ' || v_invoice_number, v_currency, v_eff_rate, v_doc_total, p_company_id, p_branch_id),
    (v_journal_id, v_inventory_account_id, NULL, 0, v_base_subtotal,
     'خصم مخزون مرتجع - ' || v_invoice_number, v_currency, v_eff_rate, v_doc_subtotal, p_company_id, p_branch_id);

  UPDATE journal_entries SET status = 'posted' WHERE id = v_journal_id;

  UPDATE invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = 0,
      total_amount             = v_base_total,
      status                   = 'posted'
  WHERE id = v_invoice_id;

  RETURN jsonb_build_object(
    'id', v_invoice_id,
    'invoice_number', v_invoice_number,
    'total_base', v_base_total,
    'total_document_amount', v_doc_total,
    'currency', v_currency,
    'status', 'posted'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text) TO authenticated, service_role;

COMMIT;
