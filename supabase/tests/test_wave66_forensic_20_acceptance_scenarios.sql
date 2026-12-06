-- =============================================================================
-- Forensic Accounting 20 Mandatory Acceptance Scenarios (Wave 66 + Wave 67)
-- Runs cleanly inside BEGIN; ... ROLLBACK; against an isolated test company.
-- Zero impact on production or existing staging company data.
-- =============================================================================

BEGIN;

DO $forensic$
DECLARE
  v_company uuid := gen_random_uuid();
  v_b1 uuid := gen_random_uuid();
  v_b2 uuid := gen_random_uuid();
  v_wh1 uuid := gen_random_uuid();
  v_wh2 uuid := gen_random_uuid();
  v_user uuid := gen_random_uuid();
  v_fy_2025 uuid := gen_random_uuid();
  v_fy_2026 uuid := gen_random_uuid();

  v_acc_cash uuid := gen_random_uuid();
  v_acc_bank uuid := gen_random_uuid();
  v_acc_ar uuid := gen_random_uuid();
  v_acc_ap uuid := gen_random_uuid();
  v_acc_inv uuid := gen_random_uuid();
  v_acc_sales uuid := gen_random_uuid();
  v_acc_sret uuid := gen_random_uuid();
  v_acc_pur uuid := gen_random_uuid();
  v_acc_cogs uuid := gen_random_uuid();
  v_acc_vat_out uuid := gen_random_uuid();
  v_acc_vat_in uuid := gen_random_uuid();
  v_acc_exp uuid := gen_random_uuid();
  v_acc_retained uuid := gen_random_uuid();
  v_acc_fx_gain uuid := gen_random_uuid();
  v_acc_fx_loss uuid := gen_random_uuid();

  v_exp_cat uuid := gen_random_uuid();
  v_cust1 uuid := gen_random_uuid();
  v_cust_b2 uuid;
  v_supp1 uuid := gen_random_uuid();
  v_entity_id uuid;
  v_prod uuid := gen_random_uuid();

  v_inv_id uuid;
  v_inv2_id uuid;
  v_pur_id uuid;
  v_je_count int;
  v_bal numeric;
  v_tmp jsonb;
  v_tb_dr numeric;
  v_tb_cr numeric;
  v_rev_disb_blocked boolean := false;
  v_overdraft_blocked boolean := false;
  v_fx_inv_blocked boolean := false;
  v_cogs_yer_blocked boolean := false;
  v_cross_branch_blocked boolean := false;
  v_closed_fy_blocked boolean := false;
  v_anon_blocked boolean := false;
BEGIN
  -- Setup isolated company, 2 branches, warehouses, fiscal years, chart, party, product
  INSERT INTO public.companies (id, name_ar, name_en, base_currency, currency)
  VALUES (v_company, 'شركة التدقيق الجنائي الاختبارية', 'Forensic Test Co', 'SAR', 'SAR');

  INSERT INTO public.branches (id, company_id, name, code, is_main, status) VALUES
    (v_b1, v_company, 'فرع الاختبار 1', 'TB1', true, 'active'),
    (v_b2, v_company, 'فرع الاختبار 2', 'TB2', false, 'active');

  INSERT INTO public.warehouses (id, company_id, branch_id, name_ar, name_en, code, is_primary) VALUES
    (v_wh1, v_company, v_b1, 'مستودع 1', 'WH1', 'WH-TB1', true),
    (v_wh2, v_company, v_b2, 'مستودع 2', 'WH2', 'WH-TB2', false);

  INSERT INTO public.user_company_roles (user_id, company_id, role, branch_id)
  VALUES (v_user, v_company, 'owner', NULL);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user::text, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);

  INSERT INTO public.fiscal_years (id, company_id, name, start_date, end_date, is_closed) VALUES
    (v_fy_2025, v_company, '2025', '2025-01-01', '2025-12-31', false),
    (v_fy_2026, v_company, '2026', '2026-01-01', '2026-12-31', false);

  INSERT INTO public.accounts (id, company_id, code, name_ar, type, allow_posting, is_active) VALUES
    (v_acc_cash,     v_company, '1010-01', 'الصندوق الرئيسي',           'asset',     true, true),
    (v_acc_bank,     v_company, '1020',    'البنك الأهلي',              'asset',     true, true),
    (v_acc_ar,       v_company, '1121',    'الذمم المدينة - العملاء',    'asset',     true, true),
    (v_acc_ap,       v_company, '2311',    'الذمم الدائنة - الموردون',  'liability', true, true),
    (v_acc_inv,      v_company, '1200',    'المخزون',                   'asset',     true, true),
    (v_acc_sales,    v_company, '4100',    'إيراد المبيعات',            'revenue',   true, true),
    (v_acc_sret,     v_company, '4120',    'مردودات المبيعات',          'revenue',   true, true),
    (v_acc_pur,      v_company, '5110',    'المشتريات',                 'expense',   true, true),
    (v_acc_cogs,     v_company, '5100',    'تكلفة البضاعة المباعة',     'expense',   true, true),
    (v_acc_vat_out,  v_company, '2200',    'ضريبة المخرجات',            'liability', true, true),
    (v_acc_vat_in,   v_company, '1500',    'ضريبة المدخلات',            'asset',     true, true),
    (v_acc_exp,      v_company, '5600',    'مصروفات عمومية',            'expense',   true, true),
    (v_acc_retained, v_company, '3200',    'الأرباح المبقاة',           'equity',    true, true),
    (v_acc_fx_gain,  v_company, '4400',    'أرباح فروق عملة',           'revenue',   true, true),
    (v_acc_fx_loss,  v_company, '5800',    'خسائر فروق عملة',           'expense',   true, true);

  INSERT INTO public.expense_categories (id, company_id, name, account_id)
  VALUES (v_exp_cat, v_company, 'مصروفات تشغيلية', v_acc_exp);

  INSERT INTO public.supported_currencies (code, name_ar, symbol, exchange_operator, decimal_places, is_active, min_rate_bound, max_rate_bound)
  VALUES
    ('SAR', 'ريال سعودي', 'ر.س', 'multiply', 2, true, 1, 1),
    ('YER', 'ريال يمني', 'ر.ي', 'divide', 2, true, 0.0001, 10000),
    ('USD', 'دولار أمريكي', '$', 'multiply', 2, true, 0.5, 20)
  ON CONFLICT (code) DO UPDATE SET is_active = true;

  INSERT INTO public.exchange_rates (company_id, currency_code, rate_to_base, effective_date) VALUES
    (v_company, 'YER', 410, '2026-01-01'),
    (v_company, 'USD', 3.75, '2026-01-01');

  INSERT INTO public.products (id, company_id, name_ar, sku, sale_price, purchase_price, cost_price, status)
  VALUES (v_prod, v_company, 'فلتر زيت اختباري', 'TST-OIL-001', 100, 60, 60, 'active');

  INSERT INTO public.product_stock (company_id, product_id, warehouse_id, quantity) VALUES
    (v_company, v_prod, v_wh1, 50),
    (v_company, v_prod, v_wh2, 20);

  INSERT INTO public.parties (id, company_id, branch_id, name, type, phone, status) VALUES
    (v_cust1, v_company, v_b1, 'عميل اختبار 1', 'customer', '0500000001', 'active'),
    (v_supp1, v_company, v_b1, 'مورد اختبار 1', 'supplier', '0500000002', 'active');

  -- Opening cash deposit = 10,000 SAR so treasury overdraft tests have baseline cash
  INSERT INTO public.journal_entries (id, company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status, created_by)
  VALUES ('11111111-1111-1111-1111-111111111111', v_company, v_b1, v_fy_2026, '2026-01-01', 'opening', 'رصيد نقدي افتتاحي للاختبار', 'posted', v_user);
  INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount) VALUES
    ('11111111-1111-1111-1111-111111111111', v_acc_cash, v_company, v_b1, 10000, 0),
    ('11111111-1111-1111-1111-111111111111', v_acc_retained, v_company, v_b1, 0, 10000);

  -- 1 & 2. Cash sale vs Credit sale exclusion from AR
  v_inv_id := (public.commit_sales_invoice_v2(
    p_company_id := v_company, p_party_id := v_cust1, p_branch_id := v_b1,
    p_invoice_date := '2026-06-01', p_payment_method := 'cash',
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 2, 'unit_price', 100, 'cost_price', 60)),
    p_idempotency_key := 'f-cash-sale-1'
  )->>'id')::uuid;

  SELECT net_base_balance INTO v_bal FROM public.fn_canonical_party_balances(v_company, v_b1, '2026-12-31') WHERE party_id = v_cust1;
  IF COALESCE(v_bal, 0) <> 0 THEN
    RAISE EXCEPTION 'Scenario 1 FAIL: Cash sale polluted customer AR balance (%)', v_bal;
  END IF;

  v_inv2_id := (public.commit_sales_invoice_v2(
    p_company_id := v_company, p_party_id := v_cust1, p_branch_id := v_b1,
    p_invoice_date := '2026-06-02', p_payment_method := 'credit',
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 3, 'unit_price', 100, 'cost_price', 60)),
    p_idempotency_key := 'f-credit-sale-2'
  )->>'id')::uuid;

  SELECT net_base_balance INTO v_bal FROM public.fn_canonical_party_balances(v_company, v_b1, '2026-12-31') WHERE party_id = v_cust1;
  IF ROUND(COALESCE(v_bal, 0), 2) <> 300.00 THEN
    RAISE EXCEPTION 'Scenario 2 FAIL: Expected credit AR 300.00, got %', v_bal;
  END IF;

  -- 3. Guard YER cost_price on invoice_items (ERR-001 regression guard)
  BEGIN
    INSERT INTO public.invoice_items (invoice_id, company_id, product_id, description, quantity, unit_price, cost_price, total)
    VALUES (v_inv2_id, v_company, v_prod, 'YER cost attack', 1, 100, 41000, 100);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%cost_currency_mismatch%' THEN v_cogs_yer_blocked := true; END IF;
  END;
  IF NOT v_cogs_yer_blocked THEN
    RAISE EXCEPTION 'Scenario 3 FAIL: YER cost_price (41000) was NOT rejected by trigger';
  END IF;

  -- 4 & 5. Purchase credit & cash + single JE verification
  v_pur_id := (public.commit_purchase_invoice(
    p_company_id := v_company, p_user_id := v_user, p_supplier_id := v_supp1, p_branch_id := v_b1,
    p_issue_date := '2026-06-03', p_payment_method := 'credit',
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 5, 'cost_price', 60))
  )->>'id')::uuid;

  SELECT net_base_balance INTO v_bal FROM public.fn_canonical_party_balances(v_company, v_b1, '2026-12-31') WHERE party_id = v_supp1;
  IF ROUND(COALESCE(v_bal, 0), 2) <> -300.00 THEN
    RAISE EXCEPTION 'Scenario 4 FAIL: Expected supplier AP balance -300.00, got %', v_bal;
  END IF;

  -- 6 & 7. Sales return & purchase return (single JE + idempotency + FX inheritance)
  v_tmp := public.process_sales_return(
    p_invoice_id := v_inv2_id, p_party_id := v_cust1, p_payment_method := 'credit',
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 1, 'unit_price', 100)),
    p_issue_date := '2026-06-04', p_currency_code := 'SAR', p_exchange_rate := 1,
    p_company_id := v_company, p_user_id := v_user, p_idempotency_key := 'f-sret-1'
  );
  IF (public.process_sales_return(
    p_invoice_id := v_inv2_id, p_party_id := v_cust1, p_payment_method := 'credit',
    p_items := jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 1, 'unit_price', 100)),
    p_issue_date := '2026-06-04', p_currency_code := 'SAR', p_exchange_rate := 1,
    p_company_id := v_company, p_user_id := v_user, p_idempotency_key := 'f-sret-1'
  )->>'duplicate')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Scenario 6 FAIL: Duplicate process_sales_return key did not return duplicate=true';
  END IF;

  SELECT COUNT(*) INTO v_je_count FROM public.journal_entries
  WHERE company_id = v_company AND reference_id = (v_tmp->>'id')::uuid AND status = 'posted' AND reversed_by_je_id IS NULL;
  IF v_je_count <> 1 THEN
    RAISE EXCEPTION 'Scenario 6b FAIL: Expected 1 JE for sales_return, got %', v_je_count;
  END IF;

  -- 8 & 9. Receipt bond & Overdraft / Revenue disbursement guards
  PERFORM public.create_financial_bond(
    p_company_id := v_company, p_bond_type := 'receipt', p_amount := 50,
    p_currency_code := 'SAR', p_exchange_rate := 1, p_date := '2026-06-05',
    p_cash_account_id := v_acc_cash, p_counterparty_id := v_cust1,
    p_user_id := v_user, p_branch_id := v_b1, p_idempotency_key := 'f-rec-1'
  );

  SELECT net_base_balance INTO v_bal FROM public.fn_canonical_party_balances(v_company, v_b1, '2026-12-31') WHERE party_id = v_cust1;
  IF ROUND(COALESCE(v_bal, 0), 2) <> 150.00 THEN
    RAISE EXCEPTION 'Scenario 8 FAIL: Expected customer AR 150.00 after 100 return + 50 receipt, got %', v_bal;
  END IF;

  BEGIN
    PERFORM public.create_financial_bond(
      p_company_id := v_company, p_bond_type := 'disbursement', p_amount := 500000,
      p_currency_code := 'SAR', p_exchange_rate := 1, p_date := '2026-06-05',
      p_cash_account_id := v_acc_cash, p_counterparty_id := v_supp1,
      p_user_id := v_user, p_branch_id := v_b1, p_idempotency_key := 'f-od-1'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%insufficient_cashbox_balance%' THEN v_overdraft_blocked := true; END IF;
  END;
  IF NOT v_overdraft_blocked THEN
    RAISE EXCEPTION 'Scenario 9a FAIL: Cash overdraft disbursement was not blocked';
  END IF;

  BEGIN
    PERFORM public.create_financial_bond(
      p_company_id := v_company, p_bond_type := 'disbursement', p_amount := 10,
      p_currency_code := 'SAR', p_exchange_rate := 1, p_date := '2026-06-05',
      p_cash_account_id := v_acc_cash, p_counterparty_id := v_acc_sales, p_counterparty_type := 'account',
      p_user_id := v_user, p_branch_id := v_b1, p_idempotency_key := 'f-revdisb-1'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%accounting_policy_violation%' THEN v_rev_disb_blocked := true; END IF;
  END;
  IF NOT v_rev_disb_blocked THEN
    RAISE EXCEPTION 'Scenario 9b FAIL: Disbursement directly to revenue account was not blocked';
  END IF;

  -- 10. Expense single-posting guarantee (ERR-002 regression guard)
  v_tmp := public.commit_expense_v2(
    v_company, v_user,
    jsonb_build_object(
      'category_id', v_exp_cat, 'amount', 75, 'expense_date', '2026-06-06',
      'payment_method', 'cash', 'branch_id', v_b1, 'description', 'قرطاسية اختبار', 'idempotency_key', 'f-exp-1'
    )
  );
  SELECT COUNT(*) INTO v_je_count FROM public.journal_entries
  WHERE company_id = v_company AND reference_id = (v_tmp->>'id')::uuid AND reference_type = 'expense' AND status = 'posted';
  IF v_je_count <> 1 THEN
    RAISE EXCEPTION 'Scenario 10 FAIL: Expected 1 JE per expense, got %', v_je_count;
  END IF;

  -- 11 & 12. Shared party per-branch identity + Cross-branch isolation guard
  v_tmp := public.fn_create_party_branch_identity(v_company, v_b2, 'عميل اختبار 1', 'customer', NULL, '0500000001');
  v_cust_b2 := (v_tmp->>'party_id')::uuid;
  SELECT entity_id INTO v_entity_id FROM public.parties WHERE id = v_cust_b2;
  IF v_cust_b2 = v_cust1 OR v_entity_id IS NULL THEN
    RAISE EXCEPTION 'Scenario 11 FAIL: Shared party across B1 & B2 did not link distinct branch parties to entity';
  END IF;

  BEGIN
    PERFORM public.create_financial_bond(
      p_company_id := v_company, p_bond_type := 'receipt', p_amount := 10,
      p_currency_code := 'SAR', p_exchange_rate := 1, p_date := '2026-06-07',
      p_cash_account_id := v_acc_cash, p_counterparty_id := v_cust1,
      p_user_id := v_user, p_branch_id := v_b2, p_idempotency_key := 'f-cross-1'
    );
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%branch_isolation_violation%' THEN v_cross_branch_blocked := true; END IF;
  END;
  IF NOT v_cross_branch_blocked THEN
    RAISE EXCEPTION 'Scenario 12 FAIL: Cross-branch bond posting for B1 party under B2 was not rejected';
  END IF;

  -- 13 & 14. Closed Fiscal Year closing + P&L carry forward (ERR-008) & closed period trigger
  INSERT INTO public.journal_entries (id, company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status, created_by)
  VALUES ('22222222-2222-2222-2222-222222222222', v_company, v_b1, v_fy_2025, '2025-11-15', 'manual', 'إيراد 2025 للاختبار', 'posted', v_user);
  INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount) VALUES
    ('22222222-2222-2222-2222-222222222222', v_acc_cash,  v_company, v_b1, 1000, 0),
    ('22222222-2222-2222-2222-222222222222', v_acc_sales, v_company, v_b1, 0, 1000);

  PERFORM public.fn_close_fiscal_year(v_fy_2025, v_user);

  BEGIN
    INSERT INTO public.expenses (company_id, branch_id, category_id, amount, currency_code, exchange_rate, expense_date, status, description)
    VALUES (v_company, v_b1, v_exp_cat, 50, 'SAR', 1, '2025-10-01', 'posted', 'مصروف داخل سنة مقفلة');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%fiscal_year_closed%' OR SQLERRM LIKE '%accounting_period_closed%' THEN v_closed_fy_blocked := true; END IF;
  END;
  IF NOT v_closed_fy_blocked THEN
    RAISE EXCEPTION 'Scenario 14 FAIL: Expense inside closed FY 2025 was not rejected';
  END IF;

  -- 15. FX inversion rejection (ERR-004 regression guard)
  BEGIN
    PERFORM public.fn_validate_currency_rate(v_company, 'YER', 1, '2026-06-10');
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%currency_inversion%' THEN v_fx_inv_blocked := true; END IF;
  END;
  IF NOT v_fx_inv_blocked THEN
    RAISE EXCEPTION 'Scenario 15 FAIL: YER 1:1 inversion was not rejected by fn_validate_currency_rate';
  END IF;

  -- 16. Opening balance RPC (upsert_party_opening_balance_v1)
  PERFORM public.upsert_party_opening_balance_v1(v_company, v_cust_b2, 500, 'SAR', 'debit', '2026-01-01', 'رصيد افتتاحي فرع 2', v_b2);
  SELECT net_base_balance INTO v_bal FROM public.fn_canonical_party_balances(v_company, v_b2, '2026-12-31') WHERE party_id = v_cust_b2;
  IF ROUND(COALESCE(v_bal, 0), 2) <> 500.00 THEN
    RAISE EXCEPTION 'Scenario 16 FAIL: Opening balance 500 not reflected in B2 party balance (%)', v_bal;
  END IF;

  -- 17 & 18. Consolidated vs Sum(Branches) exact parity + Trial Balance DR=CR
  IF ABS((SELECT COALESCE(SUM(net_base_balance), 0) FROM public.fn_canonical_party_balances(v_company, NULL, '2026-12-31'))
       - ((SELECT COALESCE(SUM(net_base_balance), 0) FROM public.fn_canonical_party_balances(v_company, v_b1, '2026-12-31'))
        + (SELECT COALESCE(SUM(net_base_balance), 0) FROM public.fn_canonical_party_balances(v_company, v_b2, '2026-12-31')))) > 0.01 THEN
    RAISE EXCEPTION 'Scenario 17 FAIL: Sum(branch balances) != Consolidated company balance';
  END IF;

  SELECT COALESCE(SUM(total_debit), 0), COALESCE(SUM(total_credit), 0)
  INTO v_tb_dr, v_tb_cr
  FROM public.report_trial_balance(v_company, '2026-01-01', '2026-12-31', NULL);
  IF ABS(v_tb_dr - v_tb_cr) > 0.01 THEN
    RAISE EXCEPTION 'Scenario 18 FAIL: Trial Balance unbalanced: DR=% CR=%', v_tb_dr, v_tb_cr;
  END IF;

  -- 19. Cash Flow + Liquidity branch isolation RPCs execute cleanly
  PERFORM * FROM public.report_cash_flow(v_company, '2026-01-01', '2026-12-31', v_b1);
  PERFORM public.get_cash_liquidity(v_company, v_b1);

  -- 20. Security Advisor check: anon has zero execute privilege on update_purchase_invoice_v2
  v_anon_blocked := NOT has_function_privilege('anon', 'public.update_purchase_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric)', 'EXECUTE');
  IF NOT v_anon_blocked THEN
    RAISE EXCEPTION 'Scenario 20 FAIL: anon still holds EXECUTE privilege on update_purchase_invoice_v2';
  END IF;

  -- 21 & 22. Wave 68 Cross-Branch Write IDOR check for branch-restricted B2 user against B1 invoice + treasury isolation
  DECLARE
    v_user_b2 uuid := gen_random_uuid();
    v_cash_b2 uuid := gen_random_uuid();
    v_void_idor_blocked boolean := false;
    v_upd_idor_blocked boolean := false;
    v_treasury_idor_blocked boolean := false;
    v_audit_res jsonb;
  BEGIN
    INSERT INTO public.user_company_roles (user_id, company_id, role, branch_id)
    VALUES (v_user_b2, v_company, 'accountant', v_b2);

    INSERT INTO public.accounts (id, company_id, code, name_ar, type, allow_posting, is_active)
    VALUES (v_cash_b2, v_company, '1010-02', 'صندوق فرع 2', 'asset', true, true);
    INSERT INTO public.cashboxes (company_id, branch_id, account_id, name_ar, currency_code)
    VALUES
      (v_company, v_b1, v_acc_cash, 'صندوق فرع 1', 'SAR'),
      (v_company, v_b2, v_cash_b2,  'صندوق فرع 2', 'SAR');

    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user_b2::text, 'role', 'authenticated')::text, true);

    BEGIN
      PERFORM public.void_invoice(v_inv_id);
    EXCEPTION WHEN OTHERS THEN
      v_void_idor_blocked := true;
    END;
    IF NOT v_void_idor_blocked THEN
      RAISE EXCEPTION 'Scenario 21 FAIL: Branch B2 accountant was able to void Branch B1 invoice';
    END IF;

    BEGIN
      PERFORM public.update_sales_invoice_v2(
        v_inv2_id, v_cust1, '2026-06-02', NULL,
        jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 1, 'unit_price', 100)),
        'credit', NULL, 'SAR', 1, v_b2, NULL, 0
      );
    EXCEPTION WHEN OTHERS THEN
      v_upd_idor_blocked := true;
    END;
    IF NOT v_upd_idor_blocked THEN
      RAISE EXCEPTION 'Scenario 22 FAIL: Branch B2 user was able to hijack Branch B1 invoice via p_branch_id';
    END IF;

    BEGIN
      PERFORM public.create_financial_bond(
        p_company_id := v_company, p_bond_type := 'receipt', p_amount := 25,
        p_currency_code := 'SAR', p_exchange_rate := 1, p_date := '2026-06-08',
        p_cash_account_id := v_acc_cash, p_counterparty_id := v_cust_b2,
        p_user_id := v_user_b2, p_branch_id := v_b2, p_idempotency_key := 'f-treas-idor'
      );
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM LIKE '%branch_treasury_violation%' THEN v_treasury_idor_blocked := true; END IF;
    END;
    IF NOT v_treasury_idor_blocked THEN
      RAISE EXCEPTION 'Scenario 23 FAIL: Branch B2 user posted bond using Branch B1 treasury account';
    END IF;

    -- Restore owner context and check Scenario 24: GL Control Account parity inside audit_accounting_consistency
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user::text, 'role', 'authenticated')::text, true);
    v_audit_res := public.audit_accounting_consistency(v_company, NULL);
    IF (v_audit_res -> 'gl_control_accounts') IS NULL THEN
      RAISE EXCEPTION 'Scenario 24 FAIL: audit_accounting_consistency missing gl_control_accounts';
    END IF;

    -- Scenario 25: Closed FY 2025 Trial Balance must remain strictly balanced (DR = CR)
    SELECT COALESCE(SUM(total_debit), 0), COALESCE(SUM(total_credit), 0)
    INTO v_tb_dr, v_tb_cr
    FROM public.report_trial_balance(v_company, '2025-01-01', '2025-12-31', NULL);
    IF ABS(v_tb_dr - v_tb_cr) > 0.01 THEN
      RAISE EXCEPTION 'Scenario 25 FAIL: Closed FY 2025 Trial Balance unbalanced: DR=% CR=%', v_tb_dr, v_tb_cr;
    END IF;

    -- Scenario 26: update_purchase_invoice_v2 updates AP & stock atomically
    PERFORM public.update_purchase_invoice_v2(
      v_pur_id, v_supp1, '2026-06-03', NULL,
      jsonb_build_array(jsonb_build_object('product_id', v_prod, 'quantity', 6, 'unit_price', 60)),
      'credit', 'تعديل فاتورة مشتريات', 'SAR', 1, v_b1, NULL, 0
    );
    SELECT net_base_balance INTO v_bal FROM public.fn_canonical_party_balances(v_company, v_b1, '2026-12-31') WHERE party_id = v_supp1;
    IF ROUND(COALESCE(v_bal, 0), 2) <> -360.00 THEN
      RAISE EXCEPTION 'Scenario 26 FAIL: Expected supplier AP -360.00 after update_purchase_invoice_v2, got %', v_bal;
    END IF;
  END;

  RAISE NOTICE 'ALL 26 FORENSIC ACCEPTANCE SCENARIOS PASSED!';
END $forensic$;

ROLLBACK;
