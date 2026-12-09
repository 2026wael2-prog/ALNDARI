-- =============================================================================
-- Wave 86: Enable Omani Riyal (OMR) Cashbox for All Branches & All 9 Exchangers
-- =============================================================================
-- 1. Cashbox (All Branches - matching 101006 YER & 101007 SAR unified pattern):
--    - Activate account `101008` ('صندوق الريال العماني', OMR, allow_posting=true)
--    - Update its `public.cashboxes` row to `branch_id = NULL, is_active = true`
--      so all branches (B1, B2, GN) resolve it cleanly via
--      `fn_get_default_cash_account(..., 'OMR', branch_id)`.
-- 2. Exchange Houses (All 9 Active Exchangers under 1030):
--    - Activate the 7 pre-existing OMR exchanger accounts (`103022`..`103028`)
--      without creating duplicates.
--    - Insert the 2 missing OMR exchanger accounts (`103034` صرافة الشرق - عماني,
--      `103035` شركة المريسي للصرافة - عماني) under parent `1030`.
-- =============================================================================

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'::uuid;
  v_parent_1030 uuid;
  v_acc_101008 uuid;
BEGIN
  -- 1. Activate 101008 (OMR Cashbox) & make its cashbox shared across all branches
  UPDATE public.accounts
  SET is_active = true,
      allow_posting = true,
      currency_code = 'OMR',
      updated_at = now()
  WHERE company_id = v_company_id
    AND code = '101008'
    AND deleted_at IS NULL
  RETURNING id INTO v_acc_101008;

  IF v_acc_101008 IS NOT NULL THEN
    IF EXISTS (
      SELECT 1 FROM public.cashboxes
      WHERE company_id = v_company_id AND account_id = v_acc_101008
    ) THEN
      UPDATE public.cashboxes
      SET branch_id = NULL,
          is_active = true,
          currency_code = 'OMR',
          name = 'صندوق الريال العماني',
          updated_at = now()
      WHERE company_id = v_company_id
        AND account_id = v_acc_101008;
    ELSE
      INSERT INTO public.cashboxes (company_id, branch_id, name, account_id, currency_code, is_active, opening_balance)
      VALUES (v_company_id, NULL, 'صندوق الريال العماني', v_acc_101008, 'OMR', true, 0);
    END IF;
  END IF;

  -- 2. Activate the 7 existing OMR exchange house accounts (103022..103028)
  UPDATE public.accounts
  SET is_active = true,
      allow_posting = true,
      currency_code = 'OMR',
      updated_at = now()
  WHERE company_id = v_company_id
    AND code IN ('103022', '103023', '103024', '103025', '103026', '103027', '103028')
    AND deleted_at IS NULL;

  -- 3. Create the 2 missing OMR exchange house accounts under 1030
  SELECT id INTO v_parent_1030
  FROM public.accounts
  WHERE company_id = v_company_id
    AND code = '1030'
    AND deleted_at IS NULL
  LIMIT 1;

  IF v_parent_1030 IS NOT NULL THEN
    INSERT INTO public.accounts (
      company_id, code, name_ar, name_en, type, currency_code, parent_id, is_active, allow_posting
    )
    SELECT v_company_id, '103034', 'صرافة الشرق - عماني', 'Al-Sharq Exchange - OMR', 'asset', 'OMR', v_parent_1030, true, true
    WHERE NOT EXISTS (
      SELECT 1 FROM public.accounts
      WHERE company_id = v_company_id AND code = '103034' AND deleted_at IS NULL
    );

    INSERT INTO public.accounts (
      company_id, code, name_ar, name_en, type, currency_code, parent_id, is_active, allow_posting
    )
    SELECT v_company_id, '103035', 'شركة المريسي للصرافة - عماني', 'Al-Muraisi Exchange - OMR', 'asset', 'OMR', v_parent_1030, true, true
    WHERE NOT EXISTS (
      SELECT 1 FROM public.accounts
      WHERE company_id = v_company_id AND code = '103035' AND deleted_at IS NULL
    );
  END IF;
END $$;
