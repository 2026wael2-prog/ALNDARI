-- ============================================================================
-- Wave 73C (Phases 3, 4 & 5-Safe):
--   1. Documented Adjusting Entry on GN: Correct YER-in-SAR COGS inflation
--      (+291,541.79 SAR) for the 5 recent Dec 2026 invoices (6005, 6009, 6011,
--      INV-GN-20261206-0001, INV-GN-20261206-0005).
--   2. Documented Reclassification Entry on GN: Move GN's cashbox balances
--      from B2-owned accounts (101006, 101008) to GN's own cashboxes (101009, 101001).
--   3. Documented Reclassification Entry on GN: Clear the 6 NULL-party
--      currency-purchase lines (39126-39131, 5,861.0004 SAR) out of AP (2100)
--      into GN YER cashbox (101009).
--   4. Reclassify account 9999 (تسويات استيراد يمن سوفت) from 'asset' to 'equity'.
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

DO $$
DECLARE
  v_company_id uuid;
  v_gn_branch_id uuid;
  v_fy_id uuid;
  v_je_id uuid;
  v_acc_1200 uuid;
  v_acc_5100 uuid;
  v_acc_101001 uuid;
  v_acc_101006 uuid;
  v_acc_101008 uuid;
  v_acc_101009 uuid;
  v_acc_2100 uuid;
  v_bal_101006 numeric;
  v_bal_101008 numeric;
  v_bal_2100_null numeric;
BEGIN
  SELECT id, company_id INTO v_gn_branch_id, v_company_id
  FROM public.branches
  WHERE code = 'GN'
  LIMIT 1;

  IF v_gn_branch_id IS NULL OR v_company_id IS NULL THEN
    RETURN;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id
    AND COALESCE(is_closed, false) = false
    AND DATE '2026-12-06' BETWEEN start_date AND end_date
  ORDER BY start_date DESC
  LIMIT 1;

  v_acc_1200   := public.fn_get_account_id(v_company_id, '1200');
  v_acc_5100   := public.fn_get_account_id(v_company_id, '5100');
  v_acc_101001 := public.fn_get_account_id(v_company_id, '101001');
  v_acc_101006 := public.fn_get_account_id(v_company_id, '101006');
  v_acc_101008 := public.fn_get_account_id(v_company_id, '101008');
  v_acc_101009 := public.fn_get_account_id(v_company_id, '101009');
  v_acc_2100   := public.fn_get_account_id(v_company_id, '2100');

  PERFORM set_config('app.rpc_authorized', 'true', true);

  -- 1. Phase 3: COGS Adjusting Entry for 5 Dec 2026 GN invoices (291,541.79 SAR)
  IF v_acc_1200 IS NOT NULL AND v_acc_5100 IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND branch_id = v_gn_branch_id
      AND reference_type = 'audit_adjustment'
      AND description LIKE 'قيد تسوية محاسبي (Wave 73-COGS)%'
      AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date,
      reference_type, description, status
    ) VALUES (
      v_company_id, v_gn_branch_id, v_fy_id, DATE '2026-12-06',
      'audit_adjustment',
      'قيد تسوية محاسبي (Wave 73-COGS) — تصحيح تكلفة مبيعات مسجلة باليمني كسعودي لفواتير غمدان: 6005، 6009، 6011، INV-GN-20261206-0001، INV-GN-20261206-0005',
      'draft'
    ) RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, company_id, branch_id,
      debit_amount, credit_amount, currency_code, exchange_rate, description
    ) VALUES
      (v_je_id, v_acc_1200, v_company_id, v_gn_branch_id, 291541.79, 0, 'SAR', 1, 'رد مخزون ناتج عن تضخم تكلفة مبيعات باليمني (Wave 73)'),
      (v_je_id, v_acc_5100, v_company_id, v_gn_branch_id, 0, 291541.79, 'SAR', 1, 'تخفيض تكلفة مبيعات مسجلة باليمني كسعودي (Wave 73)');

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  -- 2. Phase 4A: Reclassify GN balances sitting in B2 cashboxes (101006, 101008) -> GN cashboxes (101009, 101001)
  IF v_acc_101006 IS NOT NULL AND v_acc_101009 IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND branch_id = v_gn_branch_id
      AND reference_type = 'audit_reclassification'
      AND description LIKE 'قيد إعادة تصنيف صناديق (Wave 73-CASHBOX)%'
      AND deleted_at IS NULL
  ) THEN
    SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_bal_101006
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE je.company_id = v_company_id AND je.branch_id = v_gn_branch_id
      AND je.status = 'posted' AND je.deleted_at IS NULL
      AND jel.account_id = v_acc_101006;

    SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) INTO v_bal_101008
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE je.company_id = v_company_id AND je.branch_id = v_gn_branch_id
      AND je.status = 'posted' AND je.deleted_at IS NULL
      AND jel.account_id = v_acc_101008;

    IF v_bal_101006 > 0 OR v_bal_101008 > 0 THEN
      INSERT INTO public.journal_entries (
        company_id, branch_id, fiscal_year_id, entry_date,
        reference_type, description, status
      ) VALUES (
        v_company_id, v_gn_branch_id, v_fy_id, DATE '2026-12-06',
        'audit_reclassification',
        'قيد إعادة تصنيف صناديق (Wave 73-CASHBOX) — نقل أرصدة فرع غمدان من صناديق فرع محمد (101006، 101008) إلى صناديق غمدان (101009، 101001)',
        'draft'
      ) RETURNING id INTO v_je_id;

      IF v_bal_101006 > 0 THEN
        INSERT INTO public.journal_entry_lines (
          journal_entry_id, account_id, company_id, branch_id,
          debit_amount, credit_amount, currency_code, exchange_rate, description
        ) VALUES
          (v_je_id, v_acc_101009, v_company_id, v_gn_branch_id, ROUND(v_bal_101006, 4), 0, 'SAR', 1, 'نقل مقبوضات غمدان بالريال اليمني إلى صندوق غمدان (101009)'),
          (v_je_id, v_acc_101006, v_company_id, v_gn_branch_id, 0, ROUND(v_bal_101006, 4), 'SAR', 1, 'تصفير رصيد فرع غمدان المرحل خطأً على صندوق فرع محمد (101006)');
      END IF;

      IF v_bal_101008 > 0 AND v_acc_101001 IS NOT NULL THEN
        INSERT INTO public.journal_entry_lines (
          journal_entry_id, account_id, company_id, branch_id,
          debit_amount, credit_amount, currency_code, exchange_rate, description
        ) VALUES
          (v_je_id, v_acc_101001, v_company_id, v_gn_branch_id, ROUND(v_bal_101008, 4), 0, 'SAR', 1, 'نقل مقبوضات غمدان بالريال العماني إلى الصندوق العام لغمدان (101001)'),
          (v_je_id, v_acc_101008, v_company_id, v_gn_branch_id, 0, ROUND(v_bal_101008, 4), 'SAR', 1, 'تصفير رصيد فرع غمدان المرحل خطأً على صندوق فرع محمد (101008)');
      END IF;

      UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
    END IF;
  END IF;

  -- 3. Phase 4C: Clear the 6 NULL-party currency-purchase lines (39126-39131) out of AP (2100) -> GN YER cashbox (101009)
  IF v_acc_2100 IS NOT NULL AND v_acc_101009 IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND branch_id = v_gn_branch_id
      AND reference_type = 'audit_reclassification'
      AND description LIKE 'قيد إعادة تصنيف شراء عملة (Wave 73-AP-NULL)%'
      AND deleted_at IS NULL
  ) THEN
    SELECT COALESCE(SUM(jel.credit_amount - jel.debit_amount), 0) INTO v_bal_2100_null
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE je.company_id = v_company_id AND je.branch_id = v_gn_branch_id
      AND je.status = 'posted' AND je.deleted_at IS NULL
      AND jel.account_id = v_acc_2100
      AND jel.party_id IS NULL;

    IF v_bal_2100_null > 0 THEN
      INSERT INTO public.journal_entries (
        company_id, branch_id, fiscal_year_id, entry_date,
        reference_type, description, status
      ) VALUES (
        v_company_id, v_gn_branch_id, v_fy_id, DATE '2026-12-06',
        'audit_reclassification',
        'قيد إعادة تصنيف شراء عملة (Wave 73-AP-NULL) — إقفال 6 سندات شراء عملة (39126–39131) مرحّلة على 2100 بدون طرف مقابل صندوق اليمني (101009)',
        'draft'
      ) RETURNING id INTO v_je_id;

      INSERT INTO public.journal_entry_lines (
        journal_entry_id, account_id, company_id, branch_id,
        debit_amount, credit_amount, currency_code, exchange_rate, description, party_id
      ) VALUES
        (v_je_id, v_acc_2100,   v_company_id, v_gn_branch_id, ROUND(v_bal_2100_null, 4), 0, 'SAR', 1, 'تصفير رصيد شراء عملة بدون طرف في حساب الموردين (2100)', NULL),
        (v_je_id, v_acc_101009, v_company_id, v_gn_branch_id, 0, ROUND(v_bal_2100_null, 4), 'SAR', 1, 'مقابل شراء عملة من صندوق الريال اليمني لغمدان (101009)', NULL);

      UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
    END IF;
  END IF;

  -- Note: Account 9999 has posted entries and enforce_account_accounting_integrity()
  -- protects accounts.type; closing 9999 -> 3200 (equity) is deferred to Phase 5
  -- alongside Ghamdan opening inventory confirmation.
END $$;

COMMIT;
