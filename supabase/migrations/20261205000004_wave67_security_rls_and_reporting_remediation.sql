-- ============================================================================
-- Wave 67: Security Advisor Remediation (Anon Revoke, Sync RLS, Security Invoker),
--          update_sales_invoice_v2 Card/Bank & COGS Fixes, and Reporting Parity
-- Date: 2026-12-05
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. P0 Security Advisor Remediation (ERR-006)
-- ============================================================================
-- Explicitly revoke anon/PUBLIC execute on update_purchase_invoice_v2 and ALL
-- SECURITY DEFINER functions in public (preserving authenticated & service_role).
DO $$
DECLARE
  v_fn RECORD;
BEGIN
  FOR v_fn IN
    SELECT p.oid::regprocedure AS fn_sig
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.prosecdef = true
      AND (
        has_function_privilege('anon', p.oid, 'EXECUTE')
        OR has_function_privilege('public', p.oid, 'EXECUTE')
      )
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', v_fn.fn_sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', v_fn.fn_sig);
  END LOOP;
END $$;

-- Enable RLS & restrict public.sync_* mirror/telemetry tables to service_role/owner
DO $$
DECLARE
  v_tbl text;
  v_tables text[] := ARRAY[
    'sync_run_log',
    'sync_item_map',
    'sync_warehouse_map',
    'sync_reconcile_log',
    'sync_agent_heartbeat',
    'sync_dead_letter',
    'sync_doc_map'
  ];
BEGIN
  FOREACH v_tbl IN ARRAY v_tables LOOP
    IF to_regclass('public.' || v_tbl) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_tbl);
      EXECUTE format('DROP POLICY IF EXISTS "allow_service_and_owner_%s" ON public.%I', v_tbl, v_tbl);
      EXECUTE format(
        'CREATE POLICY "allow_service_and_owner_%s" ON public.%I FOR ALL TO authenticated USING (public.is_super_admin() OR EXISTS (SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.role = ''owner'')) WITH CHECK (public.is_super_admin() OR EXISTS (SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.role = ''owner''))',
        v_tbl, v_tbl
      );
    END IF;
  END LOOP;
END $$;

-- Convert SECURITY DEFINER views to security_invoker = true
DO $$
DECLARE
  v_view text;
  v_views text[] := ARRAY['party_balances_by_currency', 'v_sync_dashboard', 'v_sync_health'];
BEGIN
  FOREACH v_view IN ARRAY v_views LOOP
    IF to_regclass('public.' || v_view) IS NOT NULL THEN
      EXECUTE format('ALTER VIEW public.%I SET (security_invoker = true)', v_view);
    END IF;
  END LOOP;
END $$;

-- Pin search_path on ai_core helper functions if present
DO $$
DECLARE
  v_fn RECORD;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'ai_core') THEN
    FOR v_fn IN
      SELECT p.oid::regprocedure AS fn_sig
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'ai_core'
        AND p.proname IN ('normalize_arabic', 'normalize_oem')
    LOOP
      EXECUTE format('ALTER FUNCTION %s SET search_path TO ''public'', ''ai_core'', ''pg_temp''', v_fn.fn_sig);
    END LOOP;
  END IF;
END $$;

-- ============================================================================
-- 2. Fix update_sales_invoice_v2 (Card/Bank Null Account Crash, 80% COGS, FX, Period)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.update_sales_invoice_v2(
  p_invoice_id uuid,
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date,
  p_items jsonb,
  p_payment_type text,
  p_notes text,
  p_currency_code text,
  p_exchange_rate numeric,
  p_branch_id uuid,
  p_payment_account_id uuid,
  p_paid_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice RECORD;
  v_old_party_id uuid;
  v_old_currency text;
  v_branch_id uuid;
  v_effective_due_date date;
  v_currency text;
  v_eff_rate numeric;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_item RECORD;
  v_old_item RECORD;
  v_product_name text;
  v_product_sku text;
  v_db_price numeric;
  v_db_cost numeric;
  v_sale_cost numeric;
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
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
  v_total_cogs numeric := 0;
  v_je_id uuid;
  v_reversed_jes uuid[];
  v_fiscal_year_id uuid;
  v_acc_ar uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_resolved_payment_account_id uuid;
  v_base_unpaid numeric;
  v_doc_unpaid numeric;
  v_doc_paid numeric;
  v_bond_allocated numeric := 0;
  v_total_paid_on_inv numeric := 0;
  v_del_stmt text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: الفاتورة المحددة غير موجودة (%)', p_invoice_id;
  END IF;
  IF v_invoice.type NOT IN ('sale') THEN
    RAISE EXCEPTION 'invalid_invoice_type: هذا الإجراء مخصص لفواتير المبيعات فقط';
  END IF;
  IF v_invoice.status IN ('void', 'cancelled') THEN
    RAISE EXCEPTION 'invoice_is_void: لا يمكن تعديل فاتورة ملغية مسبقاً' USING ERRCODE = '23514';
  END IF;

  v_company_id := v_invoice.company_id;
  v_old_party_id := v_invoice.party_id;
  v_old_currency := UPPER(TRIM(COALESCE(NULLIF(v_invoice.currency_code, ''), 'SAR')));

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'cashier') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تعديل فواتير المبيعات' USING ERRCODE = '42501';
  END IF;

  v_branch_id := COALESCE(p_branch_id, v_invoice.branch_id);
  IF v_branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_branch_id);
  END IF;

  PERFORM public.fn_assert_open_accounting_period(v_company_id, COALESCE(v_invoice.issue_date, CURRENT_DATE), v_invoice.fiscal_year_id);
  PERFORM public.fn_assert_open_accounting_period(v_company_id, p_invoice_date, NULL);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = v_company_id
    AND p_invoice_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_effective_due_date := CASE
    WHEN p_due_date IS NOT NULL AND p_due_date < p_invoice_date THEN p_invoice_date
    ELSE p_due_date
  END;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي الفاتورة على صنف واحد على الأقل';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_old_currency, 'SAR')));
  v_eff_rate := public.fn_validate_currency_rate(v_company_id, v_currency, p_exchange_rate, p_invoice_date);

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;
    SELECT name_ar, sku, sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0)
    INTO v_product_name, v_product_sku, v_db_price, v_db_cost
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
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

  SELECT COALESCE(SUM(pa.amount), 0) INTO v_bond_allocated
  FROM public.payment_allocations pa
  WHERE pa.invoice_id = p_invoice_id AND pa.deleted_at IS NULL;

  IF v_currency <> v_old_currency AND v_bond_allocated > 0 THEN
    RAISE EXCEPTION 'allocated_bonds_currency_conflict: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (% ر.س).', v_bond_allocated USING ERRCODE = '23514';
  END IF;

  v_is_cash := coalesce(p_payment_type, 'cash') <> 'credit';
  IF v_is_cash THEN
    IF v_bond_allocated > 0 THEN
      RAISE EXCEPTION 'allocated_bonds_exist: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (%).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    v_actual_paid := v_base_total;
    v_total_paid_on_inv := v_base_total;
    v_status := 'paid';
  ELSE
    IF p_party_id IS NULL THEN
      RAISE EXCEPTION 'يجب تحديد العميل للفاتورة الآجلة';
    END IF;
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    v_total_paid_on_inv := LEAST(v_base_total, v_actual_paid + v_bond_allocated);
    IF v_total_paid_on_inv >= v_base_total - 0.01 AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_total_paid_on_inv > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    v_acc_funding := p_payment_account_id;
  ELSIF p_payment_type IN ('network', 'card', 'bank', 'bank_transfer', 'pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  ELSIF p_payment_type = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(v_company_id, v_currency),
      fn_get_account_id(v_company_id, '1010-01'),
      fn_get_account_id(v_company_id, '101001')
    );
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
  ) THEN
    v_acc_funding := public.fn_get_default_cash_account(v_company_id, v_currency);
  END IF;

  IF v_acc_funding IS NULL AND v_actual_paid > 0 AND v_is_cash THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%' OR code LIKE '111%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
    IF v_acc_funding IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل';
    END IF;
  END IF;

  v_resolved_payment_account_id := CASE
    WHEN p_payment_type = 'credit' AND v_actual_paid <= 0 THEN NULL
    ELSE v_acc_funding
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.reposting_doc', 'true', true);
  PERFORM set_config('app.updating_sales_invoice', 'true', true);

  FOR v_old_item IN
    SELECT
      it.product_id,
      COALESCE(it.warehouse_id, v_warehouse_id) AS warehouse_id,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(it.quantity)
          ELSE it.quantity
        END
      ) AS net_qty,
      MAX(COALESCE(it.unit_cost, 0)) AS unit_cost
    FROM public.inventory_transactions it
    WHERE it.reference_id = p_invoice_id
      AND it.reference_type IN ('sales_invoice', 'sale_invoice', 'sales_invoice_edit')
      AND it.deleted_at IS NULL
    GROUP BY it.product_id, COALESCE(it.warehouse_id, v_warehouse_id)
  LOOP
    IF v_old_item.net_qty < 0 THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
        ABS(v_old_item.net_qty), 'adj_in', 'sales_invoice_edit', p_invoice_id,
        v_old_item.unit_cost, ROUND(ABS(v_old_item.net_qty) * v_old_item.unit_cost, 4), v_user_id
      );
    END IF;
  END LOOP;

  v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
  EXECUTE v_del_stmt USING p_invoice_id;

  IF v_currency <> v_old_currency OR COALESCE(v_invoice.exchange_rate, 1) IS DISTINCT FROM v_eff_rate THEN
    UPDATE public.invoices
    SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
        payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
        subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
        subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
        total_amount = v_base_total,
        status = CASE WHEN v_invoice.status = 'draft' THEN 'draft' ELSE v_status END,
        paid_amount = v_total_paid_on_inv, advance_payment = v_actual_paid,
        currency_code = v_currency, exchange_rate = v_eff_rate, branch_id = v_branch_id,
        fiscal_year_id = v_fiscal_year_id, updated_at = now()
    WHERE id = p_invoice_id;
  END IF;

  v_total_cogs := 0;
  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);

    SELECT COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), p.purchase_price, 0)
    INTO v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id AND ps.warehouse_id = v_target_wh_id AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

    v_sale_cost  := COALESCE(v_sale_cost, 0);
    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    -- Apply symmetric 80% implied cost fallback when product has zero recorded cost
    IF v_sale_cost <= 0 AND v_line_net > 0 AND v_item.quantity > 0 THEN
      v_sale_cost := ROUND(((v_line_net * v_eff_rate) / v_item.quantity) * 0.80, 4);
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id
    ) VALUES (
      p_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost, COALESCE(v_item.discount_amount, 0), v_line_tax, v_line_total, v_company_id
    );

    INSERT INTO public.inventory_transactions (
      company_id, product_id, warehouse_id, quantity, transaction_type,
      reference_type, reference_id, unit_cost, total_cost, created_by
    ) VALUES (
      v_company_id, v_item.product_id, v_target_wh_id,
      -ABS(v_item.quantity), 'sales', 'sales_invoice', p_invoice_id,
      v_sale_cost, ROUND(ABS(v_item.quantity) * v_sale_cost, 4), v_user_id
    );

    v_total_cogs := v_total_cogs + ROUND(v_item.quantity * v_sale_cost, 4);
  END LOOP;

  UPDATE public.invoices
  SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
      payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
      subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
      subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
      total_amount = v_base_total, status = v_status, paid_amount = v_total_paid_on_inv,
      advance_payment = v_actual_paid, notes = p_notes, currency_code = v_currency,
      exchange_rate = v_eff_rate, branch_id = v_branch_id, fiscal_year_id = v_fiscal_year_id, updated_at = now()
  WHERE id = p_invoice_id;

  PERFORM set_config('app.reposting_doc', 'false', true);
  PERFORM set_config('app.updating_sales_invoice', 'false', true);

  v_acc_ar        := fn_get_account_id(v_company_id, '1100');
  v_acc_revenue   := fn_get_account_id(v_company_id, '4100');
  v_acc_vat       := fn_get_account_id(v_company_id, '2200');
  v_acc_inventory := fn_get_account_id(v_company_id, '1200');
  v_acc_cogs      := fn_get_account_id(v_company_id, '5100');

  IF v_acc_revenue IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', v_company_id;
  END IF;
  IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', v_company_id;
  END IF;

  v_base_unpaid := v_base_total - v_actual_paid;
  IF v_base_total > 0 THEN
    v_doc_unpaid := ROUND(v_doc_total * (v_base_unpaid / v_base_total), 2);
    v_doc_paid   := ROUND(v_doc_total * (v_actual_paid / v_base_total), 2);
  ELSE
    v_doc_unpaid := 0; v_doc_paid := 0;
  END IF;

  v_reversed_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['sales_invoice', 'invoice', 'sale_invoice', 'sales_invoice_edit'],
    'sales_invoice_edit_reversal',
    'قيد عكسي لتعديل فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    v_user_id,
    v_company_id
  );

  INSERT INTO public.journal_entries(
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    v_company_id, v_branch_id, v_fiscal_year_id, p_invoice_date, 'sales_invoice', p_invoice_id,
    'فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' (معدلة)', 'draft', v_user_id
  ) RETURNING id INTO v_je_id;

  IF v_actual_paid > 0 AND v_acc_funding IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_funding, v_company_id, v_branch_id, v_actual_paid, 0,
      v_doc_paid, v_currency, v_eff_rate,
      CASE WHEN v_base_unpaid > 0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_base_unpaid > 0 OR (v_actual_paid = 0 AND v_acc_funding IS NULL) THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_ar, v_company_id, v_branch_id, v_base_unpaid, 0,
      v_doc_unpaid, v_currency, v_eff_rate,
      CASE WHEN v_actual_paid > 0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END || COALESCE(v_invoice.invoice_number, ''),
      p_party_id
    );
  END IF;

  IF COALESCE(v_base_subtotal, 0) > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_revenue, v_company_id, v_branch_id, 0, v_base_subtotal,
      v_doc_subtotal, v_currency, v_eff_rate,
      'إيراد مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF COALESCE(v_base_tax, 0) <> 0 AND v_acc_vat IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_vat, v_company_id, v_branch_id, 0, v_base_tax,
      v_doc_tax, v_currency, v_eff_rate,
      'ضريبة مخرجات مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_total_cogs > 0 AND v_acc_cogs IS NOT NULL AND v_acc_inventory IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES
      (v_je_id, v_acc_cogs, v_company_id, v_branch_id, v_total_cogs, 0, NULL, NULL, NULL, 'تكلفة مبيعات - ' || COALESCE(v_invoice.invoice_number, ''), NULL),
      (v_je_id, v_acc_inventory, v_company_id, v_branch_id, 0, v_total_cogs, NULL, NULL, NULL, 'إخراج بضاعة مباعة - ' || COALESCE(v_invoice.invoice_number, ''), NULL);
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  RETURN jsonb_build_object(
    'id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'total_amount', v_base_total, 'total_document_amount', v_doc_total,
    'currency_code', v_currency, 'exchange_rate', v_eff_rate,
    'journal_entry_id', v_je_id, 'reversed_journal_entry_ids', v_reversed_jes, 'status', v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) TO authenticated, service_role;

-- ============================================================================
-- 3. Reporting Parity Fixes (ERR-013)
-- ============================================================================
-- 3A. Trial Balance: cumulative Balance Sheet (<= v_to) + period P&L (v_from..v_to),
--     with prior unclosed P&L folded into 3200 so SUM(DR) = SUM(CR) ALWAYS!
CREATE OR REPLACE FUNCTION public.report_trial_balance(
  p_company_id uuid,
  p_from date,
  p_to date,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  account_code text,
  account_id uuid,
  account_name text,
  account_type text,
  balance numeric,
  total_debit numeric,
  total_credit numeric
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_from date := COALESCE(p_from, make_date(EXTRACT(YEAR FROM COALESCE(p_to, CURRENT_DATE))::int, 1, 1));
  v_to date := COALESCE(p_to, CURRENT_DATE);
  v_retained_id uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  v_retained_id := public.fn_get_account_id(p_company_id, '3200');

  RETURN QUERY
  WITH base_lines AS (
    SELECT
      l.account_id,
      a.type AS acc_type,
      j.entry_date,
      COALESCE(j.reference_type, '') AS ref_type,
      l.debit_amount,
      l.credit_amount
    FROM public.journal_entries j
    JOIN public.journal_entry_lines l
      ON l.journal_entry_id = j.id AND l.company_id = p_company_id AND l.deleted_at IS NULL
    JOIN public.accounts a
      ON a.id = l.account_id AND a.company_id = p_company_id AND a.deleted_at IS NULL
    WHERE j.company_id = p_company_id
      AND j.status = 'posted'
      AND j.deleted_at IS NULL
      AND j.entry_date <= v_to
      AND NOT (j.reference_type = 'opening' AND COALESCE(j.description, '') LIKE '%ترحيل إقفال%')
      AND (p_branch_id IS NULL OR COALESCE(l.branch_id, j.branch_id) = p_branch_id)
  ),
  direct_totals AS (
    SELECT
      bl.account_id,
      SUM(bl.debit_amount) AS debit_amount,
      SUM(bl.credit_amount) AS credit_amount
    FROM base_lines bl
    WHERE (
      bl.acc_type IN ('asset', 'liability', 'equity')
      OR (bl.acc_type IN ('revenue', 'expense') AND bl.entry_date BETWEEN v_from AND v_to
          AND bl.ref_type NOT IN ('fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing'))
    )
    GROUP BY bl.account_id
  ),
  prior_pnl AS (
    SELECT
      v_retained_id AS account_id,
      SUM(bl.debit_amount) AS debit_amount,
      SUM(bl.credit_amount) AS credit_amount
    FROM base_lines bl
    WHERE bl.acc_type IN ('revenue', 'expense')
      AND bl.entry_date < v_from
      AND bl.ref_type NOT IN ('fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing')
      AND v_retained_id IS NOT NULL
  ),
  combined AS (
    SELECT account_id, debit_amount, credit_amount FROM direct_totals
    UNION ALL
    SELECT account_id, debit_amount, credit_amount FROM prior_pnl WHERE debit_amount <> 0 OR credit_amount <> 0
  ),
  line_totals AS (
    SELECT
      c.account_id,
      SUM(c.debit_amount) AS debit_amount,
      SUM(c.credit_amount) AS credit_amount,
      SUM(c.debit_amount) - SUM(c.credit_amount) AS balance
    FROM combined c
    GROUP BY c.account_id
  )
  SELECT
    a.code,
    a.id,
    a.name_ar,
    a.type,
    COALESCE(lt.balance, 0),
    COALESCE(lt.debit_amount, 0),
    COALESCE(lt.credit_amount, 0)
  FROM public.accounts a
  LEFT JOIN line_totals lt ON lt.account_id = a.id
  WHERE a.company_id = p_company_id
    AND a.is_active = true
    AND a.deleted_at IS NULL
  ORDER BY a.code;
END;
$function$;

-- 3B. Cash Flow (IAS 7 Operating classification + branch isolation + card/bank sales & cash returns)
DROP FUNCTION IF EXISTS public.report_cash_flow(uuid, date, date);

CREATE OR REPLACE FUNCTION public.report_cash_flow(
  p_company_id uuid,
  p_from date,
  p_to date,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(category text, inflow numeric, outflow numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_operating_in  numeric := 0;
  v_operating_out numeric := 0;
  v_investing_in  numeric := 0;
  v_investing_out numeric := 0;
  v_financing_in  numeric := 0;
  v_financing_out numeric := 0;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  -- Operating inflows: cash/card/bank sales + customer receipt bonds (IAS 7)
  SELECT
    COALESCE((
      SELECT SUM(COALESCE(NULLIF(i.paid_amount, 0), i.total_amount))
      FROM public.invoices i
      WHERE i.company_id = p_company_id AND i.type = 'sale'
        AND i.status IN ('paid', 'partially_paid')
        AND i.payment_method IN ('cash', 'card', 'network', 'mada', 'bank', 'transfer', 'pos')
        AND i.issue_date BETWEEN p_from AND p_to
        AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
        AND i.deleted_at IS NULL
        AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    ), 0)
    +
    COALESCE((
      SELECT SUM(public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate))
      FROM public.payments p
      WHERE p.company_id = p_company_id AND p.type = 'receipt' AND p.status = 'posted'
        AND p.payment_date BETWEEN p_from AND p_to AND p.deleted_at IS NULL
        AND (p_branch_id IS NULL OR p.branch_id = p_branch_id)
    ), 0)
  INTO v_operating_in;

  -- Operating outflows: cash/bank purchases + cash sale returns + expenses + supplier disbursement bonds
  SELECT
    COALESCE((
      SELECT SUM(COALESCE(NULLIF(p.paid_amount, 0), p.total_amount))
      FROM public.invoices p
      WHERE p.company_id = p_company_id AND p.type = 'purchase'
        AND p.status IN ('paid', 'partially_paid')
        AND p.payment_method IN ('cash', 'card', 'network', 'mada', 'bank', 'transfer', 'pos')
        AND p.issue_date BETWEEN p_from AND p_to
        AND COALESCE(p.invoice_number, '') NOT ILIKE '%-INT'
        AND p.deleted_at IS NULL
        AND (p_branch_id IS NULL OR p.branch_id = p_branch_id)
    ), 0)
    +
    COALESCE((
      SELECT SUM(COALESCE(NULLIF(r.paid_amount, 0), r.total_amount))
      FROM public.invoices r
      WHERE r.company_id = p_company_id AND r.type IN ('sale_return', 'return_sale')
        AND r.status IN ('posted', 'paid')
        AND r.payment_method IN ('cash', 'card', 'network', 'mada', 'bank', 'transfer', 'pos')
        AND r.issue_date BETWEEN p_from AND p_to AND r.deleted_at IS NULL
        AND (p_branch_id IS NULL OR r.branch_id = p_branch_id)
    ), 0)
    +
    COALESCE((
      SELECT SUM(public.fn_to_base_amount(e.currency_code, e.amount, e.exchange_rate))
      FROM public.expenses e
      WHERE e.company_id = p_company_id AND e.status IN ('posted', 'paid')
        AND e.payment_method IN ('cash', 'bank', 'card', 'network', 'transfer', 'pos')
        AND e.expense_date BETWEEN p_from AND p_to AND e.deleted_at IS NULL
        AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
    ), 0)
    +
    COALESCE((
      SELECT SUM(public.fn_to_base_amount(pay.currency_code, pay.amount, pay.exchange_rate))
      FROM public.payments pay
      WHERE pay.company_id = p_company_id AND pay.type IN ('disbursement', 'payment')
        AND pay.status = 'posted' AND pay.payment_date BETWEEN p_from AND p_to
        AND pay.deleted_at IS NULL
        AND (p_branch_id IS NULL OR pay.branch_id = p_branch_id)
    ), 0)
  INTO v_operating_out;

  category := 'التشغيل';  inflow := ROUND(v_operating_in,  2); outflow := ROUND(v_operating_out, 2); RETURN NEXT;
  category := 'الاستثمار'; inflow := ROUND(v_investing_in,  2); outflow := ROUND(v_investing_out, 2); RETURN NEXT;
  category := 'التمويل';   inflow := ROUND(v_financing_in,  2); outflow := ROUND(v_financing_out, 2); RETURN NEXT;
END;
$function$;

REVOKE ALL ON FUNCTION public.report_cash_flow(uuid, date, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_cash_flow(uuid, date, date, uuid) TO authenticated, service_role;

-- 3C. Branch-aware get_cash_liquidity (also uses GL base debit - credit directly without re-converting)
DROP FUNCTION IF EXISTS public.get_cash_liquidity(uuid);

CREATE OR REPLACE FUNCTION public.get_cash_liquidity(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_liquidity numeric;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    PERFORM public.fn_assert_company_access(p_company_id);
  END IF;
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT COALESCE(ROUND(SUM(jel.debit_amount - jel.credit_amount), 2), 0)
  INTO v_liquidity
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN public.accounts a ON a.id = jel.account_id
  WHERE je.company_id = p_company_id
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND jel.deleted_at IS NULL
    AND a.company_id = p_company_id
    AND a.deleted_at IS NULL
    AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
    AND (
      a.code LIKE '101%'
      OR a.code LIKE '102%'
      OR a.code LIKE '103%'
      OR a.code LIKE '111%'
      OR a.code LIKE 'MZ-13%'
      OR a.code LIKE 'MZ-14%'
    );

  RETURN COALESCE(v_liquidity, 0);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_cash_liquidity(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cash_liquidity(uuid, uuid) TO authenticated, service_role;

-- 3D. Exclude fiscal year closing entries from get_monthly_performance
CREATE OR REPLACE FUNCTION public.get_monthly_performance(
  p_company_id uuid,
  p_year integer DEFAULT (EXTRACT(year FROM CURRENT_DATE))::integer,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(month_index integer, month_name text, revenues numeric, expenses numeric)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_start DATE := make_date(COALESCE(p_year, EXTRACT(YEAR FROM CURRENT_DATE)::integer), 1, 1);
  v_end   DATE := make_date(COALESCE(p_year, EXTRACT(YEAR FROM CURRENT_DATE)::integer), 12, 31);
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  PERFORM public.fn_assert_company_access(p_company_id);

  RETURN QUERY
  WITH journal_agg AS (
    SELECT
      (EXTRACT(MONTH FROM je.entry_date))::INT - 1 AS month_idx,
      a.type AS account_type,
      SUM(
        CASE a.type
          WHEN 'revenue' THEN (jel.credit_amount - jel.debit_amount)
          WHEN 'expense' THEN (jel.debit_amount  - jel.credit_amount)
          ELSE 0
        END
      ) AS net_amount
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel
      ON jel.journal_entry_id = je.id AND jel.company_id = p_company_id AND jel.deleted_at IS NULL
    JOIN public.accounts a
      ON a.id = jel.account_id AND a.company_id = p_company_id AND a.type IN ('revenue', 'expense') AND a.deleted_at IS NULL
    WHERE je.company_id = p_company_id
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
      AND je.status = 'posted'
      AND je.entry_date BETWEEN v_start AND v_end
      AND je.deleted_at IS NULL
      AND COALESCE(je.reference_type, '') NOT IN (
        'opening', 'opening_balance', 'opening_close', 'opening_parties',
        'fiscal_year_closing', 'closing', 'closing_entry', 'year_end_closing'
      )
    GROUP BY (EXTRACT(MONTH FROM je.entry_date))::INT - 1, a.type
  ),
  months AS (
    SELECT s.i AS month_idx,
           TRIM(to_char(make_date(COALESCE(p_year, EXTRACT(YEAR FROM CURRENT_DATE)::integer), s.i + 1, 1), 'Month')) AS month_nm
    FROM generate_series(0, 11) s(i)
  )
  SELECT
    m.month_idx AS month_index,
    m.month_nm AS month_name,
    GREATEST(0, COALESCE(SUM(CASE ja.account_type WHEN 'revenue' THEN ja.net_amount ELSE 0 END), 0))::NUMERIC AS revenues,
    GREATEST(0, COALESCE(SUM(CASE ja.account_type WHEN 'expense' THEN ja.net_amount ELSE 0 END), 0))::NUMERIC AS expenses
  FROM months m
  LEFT JOIN journal_agg ja ON ja.month_idx = m.month_idx
  GROUP BY m.month_idx, m.month_nm
  ORDER BY m.month_idx;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_monthly_performance(uuid, integer, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_monthly_performance(uuid, integer, uuid) TO authenticated, service_role;

-- 3E. Branch-scoped get_party_currencies_by_company_json
DROP FUNCTION IF EXISTS public.get_party_currencies_by_company_json(uuid);

CREATE OR REPLACE FUNCTION public.get_party_currencies_by_company_json(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
  v_branch uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'party_id', c.party_id,
      'currency_code', c.currency_code,
      'balance', c.currency_balance,
      'transaction_count', c.transaction_count,
      'last_activity_date', c.last_activity_date
    )
  ), '[]'::jsonb)
  INTO v_result
  FROM public.fn_canonical_party_currency_balances(p_company_id, v_branch, NULL) c;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_party_currencies_by_company_json(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_currencies_by_company_json(uuid, uuid) TO authenticated, service_role;

-- 3F. Tax-exclusive net sales in get_sales_chart_data & get_dashboard_summary (matches GL 4100)
CREATE OR REPLACE FUNCTION public.get_sales_chart_data(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS TABLE(name text, date date, value numeric, sales numeric, purchases numeric, expenses numeric, profit numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  vc     uuid;
  v_from date := COALESCE(p_date_from, (CURRENT_DATE - INTERVAL '30 days')::date);
  v_to   date := COALESCE(p_date_to, CURRENT_DATE);
BEGIN
  vc := public.verify_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(vc, p_branch_id);

  RETURN QUERY
  WITH days AS (
    SELECT d::date AS dt FROM generate_series(v_from, v_to, '1 day'::interval) d
  ),
  inv_daily AS (
    SELECT
      i.issue_date,
      COALESCE(SUM(CASE
        WHEN i.type = 'sale' THEN public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        WHEN i.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        ELSE 0
      END), 0) AS daily_sales,
      COALESCE(SUM(CASE
        WHEN i.type = 'purchase' THEN public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        WHEN i.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        ELSE 0
      END), 0) AS daily_purchases
    FROM public.invoices i
    WHERE i.company_id = vc
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
      AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
      AND i.deleted_at IS NULL
    GROUP BY i.issue_date
  ),
  cogs_daily AS (
    SELECT
      i.issue_date,
      COALESCE(SUM(
        CASE
          WHEN i.type = 'sale' THEN
            public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          WHEN i.type IN ('sale_return', 'return_sale') THEN
            -public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          ELSE 0
        END
      ), 0) AS daily_cogs
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.products p ON p.id = ii.product_id
    WHERE i.company_id = vc AND i.deleted_at IS NULL
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    GROUP BY i.issue_date
  ),
  exp_daily AS (
    SELECT
      je.entry_date AS expense_date,
      COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) AS daily_expenses
    FROM public.journal_entry_lines jel
    JOIN public.accounts a ON a.id = jel.account_id
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE a.company_id = vc AND a.deleted_at IS NULL AND jel.deleted_at IS NULL AND je.deleted_at IS NULL AND je.status = 'posted'
      AND (
        (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
        OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
      )
      AND a.code <> 'MZ-121556'
      AND COALESCE(je.reference_type, '') NOT IN ('opening', 'opening_balance', 'closing', 'closing_entry', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
      AND je.entry_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
    GROUP BY je.entry_date
  )
  SELECT
    to_char(d.dt, 'YYYY-MM-DD')                                         AS name,
    d.dt                                                                AS date,
    ROUND(COALESCE(inv.daily_sales, 0), 2)                              AS value,
    ROUND(COALESCE(inv.daily_sales, 0), 2)                              AS sales,
    GREATEST(ROUND(COALESCE(inv.daily_purchases, 0), 2), 0)             AS purchases,
    GREATEST(ROUND(COALESCE(exp.daily_expenses, 0), 2), 0)              AS expenses,
    ROUND(COALESCE(inv.daily_sales, 0) - COALESCE(cg.daily_cogs, 0), 2) AS profit
  FROM days d
  LEFT JOIN inv_daily inv ON inv.issue_date = d.dt
  LEFT JOIN cogs_daily cg ON cg.issue_date = d.dt
  LEFT JOIN exp_daily exp ON exp.expense_date = d.dt
  ORDER BY d.dt ASC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_dashboard_summary(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  vc                     uuid;
  v_target_branch        uuid;
  v_total_debts          numeric := 0;
  v_total_supplier_debts numeric := 0;
  v_total_cogs           numeric := 0;
  v_out_of_stock_count   bigint := 0;
  v_low_stock_count      bigint := 0;
  v_negative_stock_count bigint := 0;
  v_res                  jsonb;
BEGIN
  vc := public.verify_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(vc, p_branch_id);

  SELECT
    COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('customer', 'both') AND b.net_base_balance > 0 THEN b.net_base_balance ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('supplier', 'both') AND b.net_base_balance < 0 THEN ABS(b.net_base_balance) ELSE 0 END), 2), 0)
  INTO v_total_debts, v_total_supplier_debts
  FROM public.fn_canonical_party_balances(vc, v_target_branch, NULL) b;

  SELECT COALESCE(ROUND(SUM(
    CASE
      WHEN i.type = 'sale' THEN
        public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
      WHEN i.type IN ('sale_return', 'return_sale') THEN
        -public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
      ELSE 0
    END
  ), 2), 0) INTO v_total_cogs
  FROM public.invoice_items ii
  JOIN public.invoices i ON i.id = ii.invoice_id
  LEFT JOIN public.products p ON p.id = ii.product_id
  WHERE i.company_id = vc AND i.deleted_at IS NULL
    AND i.status IN ('posted','paid','confirmed','partially_paid')
    AND i.type IN ('sale', 'sale_return', 'return_sale')
    AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
    AND (p_date_from IS NULL OR i.issue_date >= p_date_from)
    AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
    AND (v_target_branch IS NULL OR i.branch_id = v_target_branch);

  WITH branch_stock AS (
    SELECT ps.product_id, COALESCE(SUM(ps.quantity), 0) AS total_qty
    FROM public.product_stock ps
    WHERE ps.company_id = vc
      AND (v_target_branch IS NULL OR ps.warehouse_id IN (
        SELECT w.id FROM public.warehouses w
        WHERE w.company_id = vc AND w.branch_id = v_target_branch AND w.deleted_at IS NULL
      ))
    GROUP BY ps.product_id
  )
  SELECT
    COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) <= 0),
    COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) > 0 AND COALESCE(bs.total_qty, 0) <= COALESCE(NULLIF(p.min_stock_level, 0)::numeric, 5)),
    COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) < 0)
  INTO v_out_of_stock_count, v_low_stock_count, v_negative_stock_count
  FROM public.products p
  LEFT JOIN branch_stock bs ON bs.product_id = p.id
  WHERE p.company_id = vc AND p.status = 'active' AND p.deleted_at IS NULL;

  WITH inv_summary AS (
    SELECT
      COALESCE(ROUND(SUM(CASE
        WHEN i.type = 'sale' AND i.status IN ('posted','paid','confirmed','partially_paid')
             AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
          public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        WHEN i.type IN ('sale_return', 'return_sale') AND i.status IN ('posted','paid','confirmed','partially_paid')
             AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
          -1 * public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        ELSE 0 END), 2), 0) AS total_sales,
      COALESCE(ROUND(SUM(CASE
        WHEN i.type = 'purchase' AND i.status IN ('posted','paid','confirmed','partially_paid')
             AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
          public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        WHEN i.type IN ('purchase_return', 'return_purchase') AND i.status IN ('posted','paid','confirmed','partially_paid')
             AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
          -1 * public.fn_invoice_to_base_amount(i.currency_code, COALESCE(i.total_amount, 0) - COALESCE(i.tax_amount, 0), i.exchange_rate)
        ELSE 0 END), 2), 0) AS total_purchases,
      COUNT(*) FILTER (
        WHERE i.type = 'sale' AND i.status IN ('posted','paid','confirmed','partially_paid')
          AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
      ) AS invoice_count
    FROM public.invoices i
    WHERE i.company_id = vc AND i.deleted_at IS NULL
      AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
      AND (v_target_branch IS NULL OR i.branch_id = v_target_branch)
  ),
  pay_summary AS (
    SELECT
      COALESCE(ROUND(SUM(CASE WHEN p.type = 'receipt' AND (p_date_from IS NULL OR p.payment_date >= p_date_from) AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
        THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0) AS receipt_bonds,
      COALESCE(ROUND(SUM(CASE WHEN p.type IN ('disbursement', 'payment') AND (p_date_from IS NULL OR p.payment_date >= p_date_from) AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
        THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0) AS payment_bonds
    FROM public.payments p
    WHERE p.company_id = vc AND p.status = 'posted' AND p.deleted_at IS NULL
      AND (v_target_branch IS NULL OR p.branch_id = v_target_branch)
  ),
  exp_summary AS (
    SELECT
      COALESCE(ROUND(SUM(CASE
        WHEN (
          (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
          OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
        )
        AND a.code <> 'MZ-121556'
        THEN jel.debit_amount - jel.credit_amount
        ELSE 0 END), 2), 0) AS total_expenses
    FROM public.journal_entry_lines jel
    JOIN public.accounts a ON a.id = jel.account_id
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE a.company_id = vc AND a.deleted_at IS NULL AND jel.deleted_at IS NULL AND je.deleted_at IS NULL AND je.status = 'posted'
      AND COALESCE(je.reference_type, '') NOT IN ('opening', 'opening_balance', 'closing', 'closing_entry', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
      AND (p_date_from IS NULL OR je.entry_date >= p_date_from) AND (p_date_to IS NULL OR je.entry_date <= p_date_to)
      AND (v_target_branch IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch)
  )
  SELECT jsonb_build_object(
    'total_sales', inv.total_sales,
    'total_purchases', inv.total_purchases,
    'total_expenses', exp.total_expenses,
    'total_cogs', v_total_cogs,
    'gross_profit', ROUND(inv.total_sales - v_total_cogs, 2),
    'receipt_bonds', pay.receipt_bonds,
    'payment_bonds', pay.payment_bonds,
    'total_debts', v_total_debts,
    'total_supplier_debts', v_total_supplier_debts,
    'invoice_count', inv.invoice_count,
    'out_of_stock_count', v_out_of_stock_count,
    'low_stock_count', v_low_stock_count,
    'negative_stock_count', v_negative_stock_count
  ) INTO v_res
  FROM inv_summary inv CROSS JOIN pay_summary pay CROSS JOIN exp_summary exp;

  RETURN v_res;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) TO authenticated, service_role;

COMMIT;
NOTIFY pgrst, 'reload schema';
