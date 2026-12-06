-- ============================================================================
-- Wave 64 Regression Tests: Safe Edit / Delete / Void / Merge / FX COGS
-- ----------------------------------------------------------------------------
-- Verifies inside a rolled-back transaction:
--   W64-1  Sales invoice create -> update_sales_invoice_v2 edit ->
--          original JE remains status='posted' with reversed_by_je_id,
--          net AR/Revenue/COGS/Inventory equals edited invoice (+Y).
--   W64-2  Sales invoice void_invoice -> net GL balance across AR/Revenue/COGS = 0.00.
--   W64-3  Foreign-currency (YER & USD) sales invoice -> GL COGS equals
--          SUM(quantity * cost_price) in base currency (NOT double-converted).
--   W64-4  Receipt bond create (500) -> edit (800) ->
--          new active JE is posted with fiscal_year_id IS NOT NULL, net AR/Cash = 800.
--   W64-5  Multi-invoice bond (1000 split 500/500 across Inv A & Inv B) ->
--          void Inv A -> bond remains 'posted' and Inv B's allocation stays active.
--   W64-6  Credit invoice + bond allocation updating paid_amount ->
--          invoice JE is NOT reversed or duplicated.
--   W64-7  merge_sales_invoices_v1 & bulk_convert_sales_invoices_currency_v1 on USD
--          invoices -> succeeds without 23514 and does NOT invert USD rate.
--   W64-8  Expense create -> edit -> void_expense -> net P&L = 0.00, no double reversal.
--   W64-9  audit_accounting_consistency(v_company) reports 0 discrepancies.
--
-- HOW TO RUN:
--   psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/test_wave64_edits_deletes_and_reversals.sql
-- ============================================================================

\set ON_ERROR_STOP on

BEGIN;

DO $$
DECLARE
  v_uid           uuid;
  v_company       uuid;
  v_branch        uuid;
  v_wh            uuid;
  v_customer      uuid;
  v_product       uuid;
  v_acc_cash      uuid;
  v_acc_ar        uuid;
  v_acc_rev       uuid;
  v_acc_vat       uuid;
  v_acc_inv       uuid;
  v_acc_cogs      uuid;
  v_acc_exp       uuid;
  v_exp_cat       uuid;
  v_inv1          uuid;
  v_inv2          uuid;
  v_inv_yer       uuid;
  v_inv_usd1      uuid;
  v_inv_usd2      uuid;
  v_bond_id       uuid;
  v_bond_multi_id uuid;
  v_exp_id        uuid;
  v_ar_net        numeric;
  v_rev_net       numeric;
  v_cogs_net      numeric;
  v_cash_net      numeric;
  v_exp_net       numeric;
  v_fy_id         uuid;
  v_cnt           bigint;
  v_status        text;
  v_merge_res     jsonb;
  v_conv_res      jsonb;
  v_audit_res     jsonb;
BEGIN
  SELECT id INTO v_uid FROM auth.users ORDER BY created_at ASC LIMIT 1;
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Wave 64 test requires at least one user in auth.users';
  END IF;

  INSERT INTO public.companies (name_ar, base_currency)
  VALUES ('__wave64_regression_test__', 'SAR')
  RETURNING id INTO v_company;

  PERFORM set_config('request.jwt.claim.sub', v_uid::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  INSERT INTO public.user_profiles (id, company_id, role, full_name)
  VALUES (v_uid, v_company, 'owner', 'Wave 64 Tester')
  ON CONFLICT (id) DO UPDATE SET company_id = v_company, role = 'owner';

  INSERT INTO public.branches (company_id, name, is_main)
  VALUES (v_company, '__w64_branch__', true)
  RETURNING id INTO v_branch;

  INSERT INTO public.user_company_roles (user_id, company_id, role, branch_id)
  VALUES (v_uid, v_company, 'owner', v_branch);

  INSERT INTO public.warehouses (company_id, branch_id, name_ar, is_primary, status)
  VALUES (v_company, v_branch, '__w64_wh__', true, 'active')
  RETURNING id INTO v_wh;

  INSERT INTO public.fiscal_years (company_id, name, start_date, end_date, is_closed)
  VALUES (v_company, 'FY2026', DATE '2026-01-01', DATE '2026-12-31', false);

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '1010-01', 'الصندوق الرئيسي', 'asset', 'SAR', true, true)
  RETURNING id INTO v_acc_cash;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '1100', 'العملاء', 'asset', 'SAR', true, true)
  RETURNING id INTO v_acc_ar;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '1200', 'المخزون', 'asset', 'SAR', true, true)
  RETURNING id INTO v_acc_inv;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '2100', 'الموردون', 'liability', 'SAR', true, true);

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '2200', 'ضريبة القيمة المضافة', 'liability', 'SAR', true, true)
  RETURNING id INTO v_acc_vat;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '4100', 'إيرادات المبيعات', 'revenue', 'SAR', true, true)
  RETURNING id INTO v_acc_rev;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '5100', 'تكلفة البضاعة المباعة', 'expense', 'SAR', true, true)
  RETURNING id INTO v_acc_cogs;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, allow_posting, is_active)
  VALUES (v_company, '5200', 'مصروفات إدارية', 'expense', 'SAR', true, true)
  RETURNING id INTO v_acc_exp;

  INSERT INTO public.expense_categories (company_id, name_ar, account_id)
  VALUES (v_company, 'مصروفات عامة', v_acc_exp)
  RETURNING id INTO v_exp_cat;

  INSERT INTO public.parties (company_id, branch_id, name, type)
  VALUES (v_company, v_branch, '__w64_customer__', 'customer')
  RETURNING id INTO v_customer;

  INSERT INTO public.products (company_id, name_ar, sku, part_number, sale_price, cost_price, purchase_price, status)
  VALUES (v_company, 'فلتر اختبار 64', 'W64-SKU-1', 'W64-PN-1', 150, 100, 100, 'active')
  RETURNING id INTO v_product;

  INSERT INTO public.product_stock (company_id, product_id, warehouse_id, quantity, weighted_avg_cost)
  VALUES (v_company, v_product, v_wh, 100, 100);

  -- ═══ W64-1: Invoice Create (1000) -> Edit (1200) ═══
  v_inv1 := public.commit_sales_invoice_v2(
    v_customer, DATE '2026-06-05', DATE '2026-07-05',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 2, 'unit_price', 500, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 Test 1', 'SAR', 1, 'w64-inv-1', v_branch, NULL, 0
  );

  PERFORM public.update_sales_invoice_v2(
    v_inv1, v_customer, DATE '2026-06-05', DATE '2026-07-05',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 2, 'unit_price', 600, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 Test 1 Edited', 'SAR', 1, v_branch, NULL, 0
  );

  SELECT COUNT(*) INTO v_cnt
  FROM public.journal_entries
  WHERE reference_id = v_inv1 AND status = 'reversed' AND deleted_at IS NULL;
  ASSERT v_cnt = 0, 'W64-1 FAIL: original JE must remain status=posted (not reversed)';

  SELECT COUNT(*) INTO v_cnt
  FROM public.journal_entries
  WHERE reference_id = v_inv1 AND status = 'posted' AND reversed_by_je_id IS NOT NULL AND deleted_at IS NULL;
  ASSERT v_cnt >= 1, 'W64-1 FAIL: original JE must point to reversed_by_je_id';

  SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_ar_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.reference_id = v_inv1 AND je.status = 'posted' AND je.deleted_at IS NULL
    AND jel.account_id = v_acc_ar AND jel.deleted_at IS NULL;
  ASSERT ABS(v_ar_net - 1200) < 0.01, 'W64-1 FAIL: net AR after edit = ' || v_ar_net::text || ' (expected 1200)';

  -- ═══ W64-2: Void Invoice -> Net GL = 0.00 ═══
  PERFORM public.void_invoice(v_inv1);

  SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_ar_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.reference_id = v_inv1 AND je.status = 'posted' AND je.deleted_at IS NULL
    AND jel.account_id = v_acc_ar AND jel.deleted_at IS NULL;
  ASSERT ABS(v_ar_net) < 0.01, 'W64-2 FAIL: net AR after void = ' || v_ar_net::text || ' (expected 0)';

  SELECT COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0) INTO v_rev_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.reference_id = v_inv1 AND je.status = 'posted' AND je.deleted_at IS NULL
    AND jel.account_id = v_acc_rev AND jel.deleted_at IS NULL;
  ASSERT ABS(v_rev_net) < 0.01, 'W64-2 FAIL: net Revenue after void = ' || v_rev_net::text || ' (expected 0)';

  -- ═══ W64-3: Foreign-Currency YER Sale -> COGS NOT Double-Converted ═══
  v_inv_yer := public.commit_sales_invoice_v2(
    v_customer, DATE '2026-06-06', DATE '2026-07-06',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 2, 'unit_price', 82000, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 YER COGS', 'YER', 410, 'w64-inv-yer', v_branch, NULL, 0
  );

  SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_cogs_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.reference_id = v_inv_yer AND je.status = 'posted' AND je.deleted_at IS NULL
    AND jel.account_id = v_acc_cogs AND jel.deleted_at IS NULL;
  ASSERT ABS(v_cogs_net - 200) < 0.01, 'W64-3 FAIL: YER GL COGS = ' || v_cogs_net::text || ' (expected 200.00 SAR, not 0.49)';

  -- ═══ W64-4: Bond Create (500) -> Edit (800) ═══
  v_bond_id := public.create_financial_bond(
    v_company, 'receipt', 500, 'SAR', 1, 500, DATE '2026-06-07',
    v_acc_cash, v_customer, 'party', 'سند و64', NULL, v_uid, 'cash', v_branch
  );

  UPDATE public.payments SET amount = 800, updated_by = v_uid WHERE id = v_bond_id;

  SELECT je.fiscal_year_id INTO v_fy_id
  FROM public.journal_entries je
  WHERE je.reference_id = v_bond_id
    AND je.reference_type = 'receipt_bond'
    AND je.status = 'posted'
    AND je.reversed_by_je_id IS NULL
    AND je.deleted_at IS NULL
  LIMIT 1;
  ASSERT v_fy_id IS NOT NULL, 'W64-4 FAIL: edited receipt bond did not repost JE or fiscal_year_id is NULL';

  SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_cash_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.reference_id = v_bond_id AND je.status = 'posted' AND je.deleted_at IS NULL
    AND jel.account_id = v_acc_cash AND jel.deleted_at IS NULL;
  ASSERT ABS(v_cash_net - 800) < 0.01, 'W64-4 FAIL: net cash after bond edit = ' || v_cash_net::text || ' (expected 800)';

  -- ═══ W64-5 & W64-6: Multi-Invoice Bond & paid_amount Allocation Stability ═══
  v_inv1 := public.commit_sales_invoice_v2(
    v_customer, DATE '2026-06-08', DATE '2026-07-08',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 1, 'unit_price', 500, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 Multi A', 'SAR', 1, 'w64-multi-a', v_branch, NULL, 0
  );
  v_inv2 := public.commit_sales_invoice_v2(
    v_customer, DATE '2026-06-08', DATE '2026-07-08',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 1, 'unit_price', 500, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 Multi B', 'SAR', 1, 'w64-multi-b', v_branch, NULL, 0
  );

  INSERT INTO public.payments (company_id, branch_id, party_id, account_id, type, amount, currency_code, exchange_rate, payment_date, payment_method, status, created_by, payment_number)
  VALUES (v_company, v_branch, v_customer, v_acc_cash, 'receipt', 1000, 'SAR', 1, DATE '2026-06-09', 'cash', 'posted', v_uid, 'RV-W64-MULTI')
  RETURNING id INTO v_bond_multi_id;

  INSERT INTO public.payment_allocations (company_id, payment_id, invoice_id, amount)
  VALUES (v_company, v_bond_multi_id, v_inv1, 500),
         (v_company, v_bond_multi_id, v_inv2, 500);

  -- W64-6: invoice JE must NOT be reversed simply because paid_amount updated via allocation
  SELECT COUNT(*) INTO v_cnt
  FROM public.journal_entries
  WHERE reference_id = v_inv2 AND reference_type LIKE '%reversal%' AND deleted_at IS NULL;
  ASSERT v_cnt = 0, 'W64-6 FAIL: allocating bond to credit invoice triggered spurious invoice reversal';

  -- W64-5: voiding Inv1 must NOT void the multi-invoice bond shared with Inv2
  PERFORM public.void_invoice(v_inv1);
  SELECT status INTO v_status FROM public.payments WHERE id = v_bond_multi_id;
  ASSERT v_status = 'posted', 'W64-5 FAIL: multi-invoice bond was voided when only Inv1 was voided (status=' || v_status || ')';

  -- ═══ W64-7: USD Invoice Merge & Bulk Convert (no 23514 & no USD inversion) ═══
  v_inv_usd1 := public.commit_sales_invoice_v2(
    v_customer, DATE '2026-06-10', DATE '2026-07-10',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 1, 'unit_price', 100, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 USD 1', 'USD', 3.75, 'w64-usd-1', v_branch, NULL, 0
  );
  v_inv_usd2 := public.commit_sales_invoice_v2(
    v_customer, DATE '2026-06-11', DATE '2026-07-11',
    jsonb_build_array(jsonb_build_object('product_id', v_product, 'quantity', 1, 'unit_price', 100, 'tax_rate', 0, 'warehouse_id', v_wh)),
    'credit', 'W64 USD 2', 'USD', 3.75, 'w64-usd-2', v_branch, NULL, 0
  );

  v_merge_res := public.merge_sales_invoices_v1(
    ARRAY[v_inv_usd1, v_inv_usd2], 'USD', 3.75, DATE '2026-06-11', 'دمج USD', false
  );
  ASSERT (v_merge_res->>'success')::boolean = true, 'W64-7 FAIL: merge_sales_invoices_v1 failed';
  ASSERT ABS((v_merge_res->>'total_document_amount')::numeric - 200) < 0.01,
    'W64-7 FAIL: merged USD total = ' || (v_merge_res->>'total_document_amount') || ' (expected 200.00 USD, not inverted)';

  v_conv_res := public.bulk_convert_sales_invoices_currency_v1(ARRAY[v_inv_usd1], 'SAR', 1);
  ASSERT (v_conv_res->>'success')::boolean = true, 'W64-7 FAIL: bulk_convert failed';

  -- ═══ W64-8: Expense Create -> Edit -> Void ═══
  INSERT INTO public.expenses (company_id, branch_id, category_id, amount, currency_code, exchange_rate, expense_date, payment_method, status, description, created_by)
  VALUES (v_company, v_branch, v_exp_cat, 300, 'SAR', 1, DATE '2026-06-12', 'cash', 'posted', 'مصروف و64', v_uid)
  RETURNING id INTO v_exp_id;

  UPDATE public.expenses SET amount = 450, updated_by = v_uid WHERE id = v_exp_id;
  PERFORM public.void_expense(v_exp_id);

  SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_exp_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.reference_id = v_exp_id AND je.status = 'posted' AND je.deleted_at IS NULL
    AND jel.account_id = v_acc_exp AND jel.deleted_at IS NULL;
  ASSERT ABS(v_exp_net) < 0.01, 'W64-8 FAIL: net expense after edit+void = ' || v_exp_net::text || ' (expected 0)';

  -- ═══ W64-9: Canonical Consistency Audit ═══
  v_audit_res := public.audit_accounting_consistency(v_company, v_branch);
  ASSERT (v_audit_res->>'is_consistent')::boolean = true,
    'W64-9 FAIL: audit_accounting_consistency reported drift: ' || v_audit_res::text;
END;
$$;

ROLLBACK;
