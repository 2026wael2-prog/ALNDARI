-- ============================================================================
-- Wave 78: Wael Branch (B1) & Mohammed Branch (B2) Balance Sheet Cleanup
-- ============================================================================
-- B1 (فرع وائل النظاري):
--   1. Align GL Inventory (1200) with physical warehouse valuation (2,786,274.27 SAR)
--      against Opening Equity (3200).
--   2. Clear Wave 74 negative opening balance on SAR cashbox 101007 (-91,671.33 SAR)
--      against Opening Equity (3200) so 101007 reflects actual cash (+200.00 SAR).
--   3. Clear opening balance shortfall on Kuraimi SAR exchange 103009 (-1,151.20 SAR)
--      against Opening Equity (3200).
-- B2 (فرع محمد):
--   1. Align GL Inventory (1200) with physical warehouse valuation (637.42 SAR)
--      against Opening Equity (3200).
--   2. Reclassify anomalous credit expense balance on 5200 (-499.11 SAR) to 3200.
-- All entries are balanced, idempotent, non-destructive, and preserve max_variance = 0.
-- ============================================================================

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_b1_id uuid := 'd8771318-20f8-4260-9ac6-e40c3378a5e1';
  v_b2_id uuid := '746cc6b9-9d30-4c5a-b519-e98407d7dea5';
  v_fy_id uuid;
  v_acc_1200 uuid;
  v_acc_3200 uuid;
  v_acc_101007 uuid;
  v_acc_103009 uuid;
  v_acc_5200 uuid;
  v_gl numeric;
  v_physical numeric;
  v_diff numeric;
  v_je_id uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.companies WHERE id = v_company_id) THEN
    RETURN;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND description LIKE '%Wave 78%'
      AND deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id AND is_closed = false
  ORDER BY start_date DESC LIMIT 1;

  SELECT id INTO v_acc_1200 FROM public.accounts WHERE company_id = v_company_id AND code = '1200' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_3200 FROM public.accounts WHERE company_id = v_company_id AND code = '3200' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_101007 FROM public.accounts WHERE company_id = v_company_id AND code = '101007' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_103009 FROM public.accounts WHERE company_id = v_company_id AND code = '103009' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_5200 FROM public.accounts WHERE company_id = v_company_id AND code = '5200' AND deleted_at IS NULL LIMIT 1;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  -- ==================== B1 (فرع وائل النظاري) ====================

  -- B1-1) Align GL Inventory (1200) with physical stock valuation
  SELECT ROUND(COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0), 2)
  INTO v_gl
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_b1_id
    AND jel.account_id = v_acc_1200;

  SELECT ROUND(COALESCE(SUM(COALESCE(ps.quantity, 0) * COALESCE(p.cost_price, 0)), 0), 2)
  INTO v_physical
  FROM public.warehouses w
  JOIN public.product_stock ps ON ps.warehouse_id = w.id
  JOIN public.products p ON p.id = ps.product_id AND p.deleted_at IS NULL
  WHERE w.company_id = v_company_id AND w.branch_id = v_b1_id AND w.deleted_at IS NULL;

  v_diff := ROUND(v_physical - v_gl, 2);
  IF v_acc_1200 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_diff > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_b1_id, v_fy_id, CURRENT_DATE, 'opening',
      'إثبات الرصيد الافتتاحي للمخزون ومطابقة دفتر الأستاذ (1200) مع الجرد الفعلي لمستودعات فرع وائل — Wave 78',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_1200, v_company_id, v_b1_id, v_diff, 0, 'SAR', 1, 'إثبات رصيد المخزون الافتتاحي لفرع وائل مطابقاً للجرد الفعلي (Wave 78)'),
      (v_je_id, v_acc_3200, v_company_id, v_b1_id, 0, v_diff, 'SAR', 1, 'مقابل إثبات رصيد المخزون الافتتاحي لفرع وائل (Wave 78)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- B1-2) Clear Wave 74 negative opening balance on SAR cashbox 101007
  SELECT ROUND(COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0), 2)
  INTO v_diff
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_b1_id
    AND jel.account_id = v_acc_101007
    AND je.reference_type = 'audit_reclassification';

  IF v_acc_101007 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_diff > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_b1_id, v_fy_id, CURRENT_DATE, 'audit_adjustment',
      'تسوية الرصيد الافتتاحي السالب لصندوق الريال السعودي (101007) مقابل الأرصدة الافتتاحية (3200) — فرع وائل (Wave 78)',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_101007, v_company_id, v_b1_id, v_diff, 0, 'SAR', 1, 'تغطية الرصيد الافتتاحي السالب لصندوق السعودي (Wave 78)'),
      (v_je_id, v_acc_3200, v_company_id, v_b1_id, 0, v_diff, 'SAR', 1, 'مقابل تسوية الرصيد الافتتاحي لصندوق السعودي (Wave 78)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- B1-3) Clear negative balance on Kuraimi SAR exchange 103009
  SELECT ROUND(COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0), 2)
  INTO v_diff
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_b1_id
    AND jel.account_id = v_acc_103009;

  IF v_acc_103009 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_diff > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_b1_id, v_fy_id, CURRENT_DATE, 'audit_adjustment',
      'تسوية الرصيد الافتتاحي السالب لصرافة الكريمي سعودي (103009) مقابل الأرصدة الافتتاحية (3200) — فرع وائل (Wave 78)',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_103009, v_company_id, v_b1_id, v_diff, 0, 'SAR', 1, 'تغطية الرصيد الافتتاحي لصرافة الكريمي سعودي (Wave 78)'),
      (v_je_id, v_acc_3200, v_company_id, v_b1_id, 0, v_diff, 'SAR', 1, 'مقابل تسوية الرصيد الافتتاحي لصرافة الكريمي سعودي (Wave 78)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- ==================== B2 (فرع محمد) ====================

  -- B2-1) Align GL Inventory (1200) with physical stock valuation
  SELECT ROUND(COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0), 2)
  INTO v_gl
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_b2_id
    AND jel.account_id = v_acc_1200;

  SELECT ROUND(COALESCE(SUM(COALESCE(ps.quantity, 0) * COALESCE(p.cost_price, 0)), 0), 2)
  INTO v_physical
  FROM public.warehouses w
  JOIN public.product_stock ps ON ps.warehouse_id = w.id
  JOIN public.products p ON p.id = ps.product_id AND p.deleted_at IS NULL
  WHERE w.company_id = v_company_id AND w.branch_id = v_b2_id AND w.deleted_at IS NULL;

  v_diff := ROUND(v_physical - v_gl, 2);
  IF v_acc_1200 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_diff > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_b2_id, v_fy_id, CURRENT_DATE, 'opening',
      'إثبات الرصيد الافتتاحي للمخزون ومطابقة دفتر الأستاذ (1200) مع الجرد الفعلي لمستودعات فرع محمد — Wave 78',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_1200, v_company_id, v_b2_id, v_diff, 0, 'SAR', 1, 'إثبات رصيد المخزون الافتتاحي لفرع محمد مطابقاً للجرد الفعلي (Wave 78)'),
      (v_je_id, v_acc_3200, v_company_id, v_b2_id, 0, v_diff, 'SAR', 1, 'مقابل إثبات رصيد المخزون الافتتاحي لفرع محمد (Wave 78)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- B2-2) Clear anomalous negative expense balance on 5200 (-499.11 SAR) into 3200
  SELECT ROUND(COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0), 2)
  INTO v_diff
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE je.company_id = v_company_id AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
    AND COALESCE(jel.branch_id, je.branch_id) = v_b2_id
    AND jel.account_id = v_acc_5200;

  IF v_acc_5200 IS NOT NULL AND v_acc_3200 IS NOT NULL AND v_diff > 0 THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date, reference_type, description, status
    ) VALUES (
      v_company_id, v_b2_id, v_fy_id, CURRENT_DATE, 'audit_reclassification',
      'تصفير الرصيد الدائن الشاذ في مصروفات تشغيلية عامة (5200) إلى الأرصدة الافتتاحية (3200) — فرع محمد (Wave 78)',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_5200, v_company_id, v_b2_id, v_diff, 0, 'SAR', 1, 'تصفير رصيد مصروف دائن شاذ في فرع محمد (Wave 78)'),
      (v_je_id, v_acc_3200, v_company_id, v_b2_id, 0, v_diff, 'SAR', 1, 'مقابل تصفير رصيد مصروف دائن شاذ في فرع محمد (Wave 78)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;
END $$;
