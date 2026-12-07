-- ============================================================================
-- Wave 77: Ghamdan Branch (GN) Balance Sheet & Chart of Accounts Cleanup
-- ============================================================================
-- 1. Reclassify inter-branch balance of Wael Adel Al-Nadary (1,893,535.15 SAR)
--    from AP (2100) to Inter-Branch Current Account (3300, equity) so 2100
--    reflects true external suppliers only.
-- 2. Close temporary YemenSoft import clearing account 9999 (-472,556.53 SAR)
--    into Opening Equity (3200).
-- 3. Clear legacy negative opening credit on SAR cashbox 101007 (-68,651.05 SAR)
--    against Opening Equity (3200) so 101007 reflects actual cash balance (+70.00 SAR).
-- 4. Post GN opening inventory alignment on 1200 against Opening Equity (3200)
--    so GL Inventory (1200) matches physical warehouse valuation (product_stock * cost_price).
-- All entries are balanced, idempotent, non-destructive, and preserve max_variance = 0.
-- ============================================================================

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_gn_id uuid := '9c2e5d71-3a8f-4b6c-8d24-1e7f0a9b6c58';
  v_wael_party_id uuid := 'e9eff369-4078-42df-975a-e75aa50497a7';
  v_fy_id uuid;
  v_acc_2100 uuid;
  v_acc_3300 uuid;
  v_acc_9999 uuid;
  v_acc_3200 uuid;
  v_acc_101007 uuid;
  v_acc_1200 uuid;
  v_wael_2100_cr numeric;
  v_9999_net numeric;
  v_101007_net numeric;
  v_1200_gl numeric;
  v_1200_physical numeric;
  v_1200_diff numeric;
  v_je_id uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.companies WHERE id = v_company_id) THEN
    RETURN;
  END IF;

  -- Idempotency guard
  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND branch_id = v_gn_id
      AND description LIKE '%Wave 77%'
      AND deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id AND is_closed = false
  ORDER BY start_date DESC LIMIT 1;

  SELECT id INTO v_acc_2100 FROM public.accounts WHERE company_id = v_company_id AND code = '2100' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_3300 FROM public.accounts WHERE company_id = v_company_id AND code = '3300' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_9999 FROM public.accounts WHERE company_id = v_company_id AND code = '9999' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_3200 FROM public.accounts WHERE company_id = v_company_id AND code = '3200' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_101007 FROM public.accounts WHERE company_id = v_company_id AND code = '101007' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_1200 FROM public.accounts WHERE company_id = v_company_id AND code = '1200' AND deleted_at IS NULL LIMIT 1;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  -- 1) Reclassify Wael Adel Al-Nadary inter-branch credit from 2100 (AP) to 3300 (Inter-Branch)
  SELECT ROUND(COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0), 2)
  INTO v_wael_2100_cr
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_gn_id
    AND jel.account_id = v_acc_2100
    AND jel.party_id = v_wael_party_id;

  IF v_acc_2100 IS NOT NULL AND v_acc_3300 IS NOT NULL AND v_wael_2100_cr > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_gn_id, v_fy_id, CURRENT_DATE, 'audit_reclassification',
      'إعادة تصنيف الحساب البيني لفرع وائل من الموردين (2100) إلى جاري الفروع (3300) — Wave 77',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, party_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_2100, v_wael_party_id, v_company_id, v_gn_id, v_wael_2100_cr, 0, 'SAR', 1, 'نقل صافي التوريد البيني لوائل النظاري من حساب الموردين (Wave 77)'),
      (v_je_id, v_acc_3300, NULL, v_company_id, v_gn_id, 0, v_wael_2100_cr, 'SAR', 1, 'إثبات صافي التوريد البيني لفرع وائل في جاري الفروع (Wave 77)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- 2) Close temporary import clearing account 9999 into Opening Equity 3200
  SELECT ROUND(COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0), 2)
  INTO v_9999_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_gn_id
    AND jel.account_id = v_acc_9999;

  IF v_acc_9999 IS NOT NULL AND v_acc_3200 IS NOT NULL AND ABS(v_9999_net) > 0.005 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_gn_id, v_fy_id, CURRENT_DATE, 'audit_reclassification',
      'إقفال حساب تسويات استيراد يمن سوفت (9999) في الأرصدة الافتتاحية (3200) — فرع غمدان (Wave 77)',
      'draft'
    ) RETURNING id INTO v_je_id;

    IF v_9999_net < 0 THEN
      INSERT INTO public.journal_entry_lines (
        journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
      ) VALUES
        (v_je_id, v_acc_9999, v_company_id, v_gn_id, ABS(v_9999_net), 0, 'SAR', 1, 'تصفير حساب تسويات استيراد يمن سوفت (Wave 77)'),
        (v_je_id, v_acc_3200, v_company_id, v_gn_id, 0, ABS(v_9999_net), 'SAR', 1, 'إقفال تسويات استيراد يمن سوفت في الأرصدة الافتتاحية (Wave 77)');
    ELSE
      INSERT INTO public.journal_entry_lines (
        journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
      ) VALUES
        (v_je_id, v_acc_3200, v_company_id, v_gn_id, v_9999_net, 0, 'SAR', 1, 'إقفال تسويات استيراد يمن سوفت في الأرصدة الافتتاحية (Wave 77)'),
        (v_je_id, v_acc_9999, v_company_id, v_gn_id, 0, v_9999_net, 'SAR', 1, 'تصفير حساب تسويات استيراد يمن سوفت (Wave 77)');
    END IF;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- 3) Clear legacy Wave 74 negative balance on SAR cashbox 101007 (-68,651.05) against Opening Equity 3200
  SELECT ROUND(COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0), 2)
  INTO v_101007_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_gn_id
    AND jel.account_id = v_acc_101007
    AND je.reference_type = 'audit_reclassification';

  IF v_acc_101007 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_101007_net > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_gn_id, v_fy_id, CURRENT_DATE, 'audit_adjustment',
      'تسوية الرصيد الافتتاحي السالب لصندوق الريال السعودي (101007) مقابل الأرصدة الافتتاحية (3200) — فرع غمدان (Wave 77)',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_101007, v_company_id, v_gn_id, v_101007_net, 0, 'SAR', 1, 'تغطية الرصيد الافتتاحي السالب لصندوق السعودي (Wave 77)'),
      (v_je_id, v_acc_3200, v_company_id, v_gn_id, 0, v_101007_net, 'SAR', 1, 'مقابل تسوية الرصيد الافتتاحي لصندوق السعودي (Wave 77)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- 4) Align GN GL Inventory (1200) with physical warehouse valuation (product_stock * cost_price)
  SELECT ROUND(COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0), 2)
  INTO v_1200_gl
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_gn_id
    AND jel.account_id = v_acc_1200;

  SELECT ROUND(COALESCE(SUM(COALESCE(ps.quantity, 0) * COALESCE(p.cost_price, 0)), 0), 2)
  INTO v_1200_physical
  FROM public.warehouses w
  JOIN public.product_stock ps ON ps.warehouse_id = w.id
  JOIN public.products p ON p.id = ps.product_id AND p.deleted_at IS NULL
  WHERE w.company_id = v_company_id AND w.branch_id = v_gn_id AND w.deleted_at IS NULL;

  v_1200_diff := ROUND(v_1200_physical - v_1200_gl, 2);

  IF v_acc_1200 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_1200_diff > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_gn_id, v_fy_id, CURRENT_DATE, 'opening',
      'إثبات الرصيد الافتتاحي للمخزون ومطابقة دفتر الأستاذ (1200) مع الجرد الفعلي لمستودعي فرع غمدان — Wave 77',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_1200, v_company_id, v_gn_id, v_1200_diff, 0, 'SAR', 1, 'إثبات رصيد المخزون الافتتاحي لفرع غمدان مطابقاً للجرد الفعلي (Wave 77)'),
      (v_je_id, v_acc_3200, v_company_id, v_gn_id, 0, v_1200_diff, 'SAR', 1, 'مقابل إثبات رصيد المخزون الافتتاحي لفرع غمدان (Wave 77)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;
END $$;
