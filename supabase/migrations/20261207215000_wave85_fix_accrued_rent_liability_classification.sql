-- =============================================================================
-- Wave 85: Fix Accrued Rent Classification (Expense -> Current Liability)
-- During audit of Wave 84 (JE #9000010656), the two frozen rent accounts
-- ('اجارات المحل + سحبيات المحل' & 'اجار المستودع بن عقيل') carried a net
-- CREDIT balance of 7,477.35 SAR (unpaid/accrued rent owed by the company).
-- Routing that credit to Expense account 3211020021 left a negative expense
-- balance (-7,477.35 SAR) on the Income Statement.
-- This migration:
--   1. Creates official Current Liability account 2141020002 ('إيجارات مستحقة غير مدفوعة')
--      under parent 214102 ('المصاريف المستحقة مصاريف').
--   2. Posts an idempotent 2-line corrective JE transferring 7,477.35 SAR from
--      3211020021 (Dr) to 2141020002 (Cr), zeroing out the negative expense and
--      properly stating the accrued rent liability on the Balance Sheet.
-- =============================================================================

DO $$
DECLARE
  v_company_id       uuid;
  v_main_branch_id   uuid;
  v_fiscal_year_id   uuid;
  v_parent_214102    uuid;
  v_acct_rent_exp    uuid;
  v_acct_rent_liab   uuid;
  v_je_id            uuid;
  v_entry_number     bigint;
  v_neg_exp_bal      numeric(14,2);
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN RETURN; END IF;

  -- Idempotency guard
  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND reference_type = 'accrued_rent_reclassification'
      AND description LIKE '%الموجة 85%'
      AND deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;

  SELECT id INTO v_main_branch_id
  FROM public.branches WHERE company_id = v_company_id AND is_main = true LIMIT 1;

  SELECT id INTO v_fiscal_year_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id AND is_closed = false
  ORDER BY start_date DESC
  LIMIT 1;

  SELECT id INTO v_parent_214102
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '214102' AND deleted_at IS NULL
  LIMIT 1;

  SELECT id INTO v_acct_rent_exp
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '3211020021' AND deleted_at IS NULL
  LIMIT 1;

  IF v_acct_rent_exp IS NULL THEN RETURN; END IF;

  -- 1. Create official Accrued Rent Liability account 2141020002 if missing
  SELECT id INTO v_acct_rent_liab
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '2141020002' AND deleted_at IS NULL
  LIMIT 1;

  IF v_acct_rent_liab IS NULL THEN
    INSERT INTO public.accounts (
      company_id, code, name_ar, name_en, type, parent_id, is_active, allow_posting, currency_code
    ) VALUES (
      v_company_id,
      '2141020002',
      'إيجارات مستحقة غير مدفوعة',
      'Accrued Rent Payable',
      'liability',
      v_parent_214102,
      true,
      true,
      'SAR'
    )
    RETURNING id INTO v_acct_rent_liab;
  END IF;

  -- 2. Check current credit (negative) balance on 3211020021
  SELECT ROUND(COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0), 2)
  INTO v_neg_exp_bal
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id AND je.status = 'posted' AND je.deleted_at IS NULL
  WHERE jel.account_id = v_acct_rent_exp
    AND jel.deleted_at IS NULL;

  -- Only reclassify if 3211020021 currently holds a credit (negative) balance
  IF v_neg_exp_bal >= -0.001 THEN
    RETURN;
  END IF;

  SELECT COALESCE(MAX(entry_number), 0) + 1 INTO v_entry_number
  FROM public.journal_entries
  WHERE company_id = v_company_id;

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_number, entry_date,
    description, reference_type, status
  ) VALUES (
    v_company_id,
    v_main_branch_id,
    v_fiscal_year_id,
    v_entry_number,
    CURRENT_DATE,
    'تصحيح تصنيف رصيد الإيجارات الدائن المستحق من حساب المصروف 3211020021 إلى حساب الالتزام 2141020002 (الموجة 85)',
    'accrued_rent_reclassification',
    'draft'
  )
  RETURNING id INTO v_je_id;

  -- Dr 3211020021 (zero out negative expense)
  INSERT INTO public.journal_entry_lines (
    company_id, journal_entry_id, account_id, branch_id, party_id,
    debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
  ) VALUES (
    v_company_id, v_je_id, v_acct_rent_exp, v_main_branch_id, NULL,
    ABS(v_neg_exp_bal), 0, 'SAR', ABS(v_neg_exp_bal), 1,
    'تصفير الرصيد الدائن الشاذ على حساب مصروف الإيجار 3211020021'
  );

  -- Cr 2141020002 (state as Current Liability - Accrued Rent Payable)
  INSERT INTO public.journal_entry_lines (
    company_id, journal_entry_id, account_id, branch_id, party_id,
    debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
  ) VALUES (
    v_company_id, v_je_id, v_acct_rent_liab, v_main_branch_id, NULL,
    0, ABS(v_neg_exp_bal), 'SAR', ABS(v_neg_exp_bal), 1,
    'إثبات التزام إيجارات مستحقة غير مدفوعة (تصحيح تصنيف الموجة 84)'
  );

  PERFORM set_config('app.rpc_authorized', 'true', true);
  UPDATE public.journal_entries
  SET status = 'posted'
  WHERE id = v_je_id;
END $$;
