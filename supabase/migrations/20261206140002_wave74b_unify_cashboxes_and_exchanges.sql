-- ============================================================================
-- Wave 74B: Unify Cashboxes (101007 SAR & 101006 YER) & Exchange Companies
--           with single-pass per-branch balance reclassification & deactivation
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

DO $$
DECLARE
  v_company_id uuid;
  v_fy_id uuid;
  v_parent_1030 uuid;
  v_acc_sar uuid;
  v_acc_yer uuid;
  v_acc_sharq_sar uuid;
  v_acc_sharq_yer uuid;
  v_acc_marisi_sar uuid;
  v_acc_marisi_yer uuid;
  v_next_code int;
  v_src_ids uuid[];
  v_branch record;
  v_je_id uuid;
  v_row record;
  v_line_curr text;
  v_line_rate numeric;
  v_line_foreign numeric;
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN
    RETURN;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id
    AND COALESCE(is_closed, false) = false
    AND DATE '2026-12-06' BETWEEN start_date AND end_date
  ORDER BY start_date DESC
  LIMIT 1;

  v_acc_yer := public.fn_get_account_id(v_company_id, '101006');
  v_acc_sar := public.fn_get_account_id(v_company_id, '101007');
  v_parent_1030 := public.fn_get_account_id(v_company_id, '1030');
  v_acc_sharq_sar := public.fn_get_account_id(v_company_id, '103003');
  v_acc_marisi_sar := public.fn_get_account_id(v_company_id, '103006');

  IF v_acc_yer IS NULL OR v_acc_sar IS NULL THEN
    RAISE EXCEPTION 'Unified cashbox accounts 101006 / 101007 not found for company %', v_company_id;
  END IF;

  -- A. Unify 101006 (YER) and 101007 (SAR)
  UPDATE public.cashboxes
  SET branch_id = NULL,
      is_active = true,
      name = CASE WHEN account_id = v_acc_yer THEN 'صندوق الريال اليمني' ELSE 'صندوق الريال السعودي' END,
      currency_code = CASE WHEN account_id = v_acc_yer THEN 'YER' ELSE 'SAR' END,
      updated_at = now()
  WHERE company_id = v_company_id
    AND account_id IN (v_acc_yer, v_acc_sar);

  -- B. Unify SAR/YER exchange companies (103008..103021)
  UPDATE public.exchange_companies ec
  SET branch_id = NULL,
      is_active = true,
      updated_at = now()
  FROM public.accounts a
  WHERE ec.account_id = a.id
    AND ec.company_id = v_company_id
    AND a.code BETWEEN '103008' AND '103021';

  -- C. Promote 103003 (الشرق) and 103006 (المريسي) out of cashboxes into exchange_companies
  IF v_acc_sharq_sar IS NOT NULL THEN
    UPDATE public.accounts SET name_ar = 'صرافة الشرق - سعودي', currency_code = 'SAR', is_active = true, updated_at = now()
    WHERE id = v_acc_sharq_sar;

    IF NOT EXISTS (SELECT 1 FROM public.exchange_companies WHERE company_id = v_company_id AND account_id = v_acc_sharq_sar) THEN
      INSERT INTO public.exchange_companies (company_id, branch_id, name, account_id, currency_code, opening_balance)
      VALUES (v_company_id, NULL, 'صرافة الشرق - سعودي', v_acc_sharq_sar, 'SAR', 0);
    END IF;
  END IF;

  IF v_acc_marisi_sar IS NOT NULL THEN
    UPDATE public.accounts SET name_ar = 'شركة المريسي للصرافة - سعودي', currency_code = 'SAR', is_active = true, updated_at = now()
    WHERE id = v_acc_marisi_sar;

    IF NOT EXISTS (SELECT 1 FROM public.exchange_companies WHERE company_id = v_company_id AND account_id = v_acc_marisi_sar) THEN
      INSERT INTO public.exchange_companies (company_id, branch_id, name, account_id, currency_code, opening_balance)
      VALUES (v_company_id, NULL, 'شركة المريسي للصرافة - سعودي', v_acc_marisi_sar, 'SAR', 0);
    END IF;
  END IF;

  SELECT COALESCE(MAX(CASE WHEN code ~ '^103[0-9]{3,}$' THEN code::int ELSE NULL END), 103031) + 1
  INTO v_next_code
  FROM public.accounts
  WHERE company_id = v_company_id;

  IF NOT EXISTS (
    SELECT 1 FROM public.exchange_companies
    WHERE company_id = v_company_id AND trim(name) = 'صرافة الشرق - يمني' AND is_active = true
  ) THEN
    WHILE EXISTS (SELECT 1 FROM public.accounts WHERE company_id = v_company_id AND code = v_next_code::text) LOOP
      v_next_code := v_next_code + 1;
    END LOOP;
    INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, parent_id, is_system, allow_posting)
    VALUES (v_company_id, v_next_code::text, 'صرافة الشرق - يمني', 'asset', 'YER', v_parent_1030, false, true)
    RETURNING id INTO v_acc_sharq_yer;

    INSERT INTO public.exchange_companies (company_id, branch_id, name, account_id, currency_code, opening_balance)
    VALUES (v_company_id, NULL, 'صرافة الشرق - يمني', v_acc_sharq_yer, 'YER', 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.exchange_companies
    WHERE company_id = v_company_id AND trim(name) = 'شركة المريسي للصرافة - يمني' AND is_active = true
  ) THEN
    WHILE EXISTS (SELECT 1 FROM public.accounts WHERE company_id = v_company_id AND code = v_next_code::text) LOOP
      v_next_code := v_next_code + 1;
    END LOOP;
    INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, parent_id, is_system, allow_posting)
    VALUES (v_company_id, v_next_code::text, 'شركة المريسي للصرافة - يمني', 'asset', 'YER', v_parent_1030, false, true)
    RETURNING id INTO v_acc_marisi_yer;

    INSERT INTO public.exchange_companies (company_id, branch_id, name, account_id, currency_code, opening_balance)
    VALUES (v_company_id, NULL, 'شركة المريسي للصرافة - يمني', v_acc_marisi_yer, 'YER', 0);
  END IF;

  -- D. Single-pass reclassification using index on journal_entry_lines(account_id)
  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF NOT EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND reference_type = 'audit_reclassification'
      AND description LIKE 'توحيد أرصدة الصناديق والصرافات (Wave 74)%'
      AND deleted_at IS NULL
  ) THEN
    CREATE TEMP TABLE tmp_wave74_map (
      src_code text PRIMARY KEY,
      src_id uuid NOT NULL,
      dst_code text NOT NULL,
      dst_id uuid NOT NULL
    ) ON COMMIT DROP;

    INSERT INTO tmp_wave74_map (src_code, src_id, dst_code, dst_id)
    SELECT m.src_code, s.id, m.dst_code, d.id
    FROM (VALUES
      ('101001', '101007'),
      ('101005', '101007'),
      ('101009', '101006'),
      ('MZ-132', '101006'),
      ('MZ-134', '101007'),
      ('MZ-135', '101007'),
      ('MZ-140', '101007'),
      ('103002', '103015'),
      ('103005', '103009'),
      ('MZ-139', '103012'),
      ('MZ-141', '103013'),
      ('MZ-143', '103011'),
      ('MZ-144', '103010'),
      ('MZ-145', '103011')
    ) AS m(src_code, dst_code)
    JOIN public.accounts s ON s.company_id = v_company_id AND s.code = m.src_code AND s.deleted_at IS NULL
    JOIN public.accounts d ON d.company_id = v_company_id AND d.code = m.dst_code AND d.deleted_at IS NULL;

    SELECT ARRAY_AGG(src_id) INTO v_src_ids FROM tmp_wave74_map;

    CREATE TEMP TABLE tmp_wave74_balances (
      branch_id uuid NOT NULL,
      src_code text NOT NULL,
      src_id uuid NOT NULL,
      dst_code text NOT NULL,
      dst_id uuid NOT NULL,
      net_sar numeric NOT NULL,
      net_foreign numeric NOT NULL
    ) ON COMMIT DROP;

    INSERT INTO tmp_wave74_balances
    SELECT
      je.branch_id,
      mp.src_code,
      mp.src_id,
      mp.dst_code,
      mp.dst_id,
      ROUND(SUM(jel.debit_amount - jel.credit_amount), 4) AS net_sar,
      ROUND(SUM(CASE WHEN jel.debit_amount >= jel.credit_amount THEN COALESCE(ABS(jel.foreign_amount), 0) ELSE -COALESCE(ABS(jel.foreign_amount), 0) END), 2) AS net_foreign
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN tmp_wave74_map mp ON mp.src_id = jel.account_id
    WHERE jel.account_id = ANY(v_src_ids)
      AND jel.company_id = v_company_id
      AND jel.deleted_at IS NULL
      AND je.company_id = v_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.branch_id IS NOT NULL
    GROUP BY je.branch_id, mp.src_code, mp.src_id, mp.dst_code, mp.dst_id
    HAVING ABS(ROUND(SUM(jel.debit_amount - jel.credit_amount), 4)) >= 0.0001;

    FOR v_branch IN
      SELECT DISTINCT b.id, b.code, b.name
      FROM public.branches b
      JOIN tmp_wave74_balances tb ON tb.branch_id = b.id
      ORDER BY b.code
    LOOP
      INSERT INTO public.journal_entries (
        company_id, branch_id, fiscal_year_id, entry_date,
        reference_type, description, status
      ) VALUES (
        v_company_id, v_branch.id, v_fy_id, DATE '2026-12-06',
        'audit_reclassification',
        'توحيد أرصدة الصناديق والصرافات (Wave 74) — ' || COALESCE(v_branch.name, v_branch.code),
        'draft'
      ) RETURNING id INTO v_je_id;

      FOR v_row IN
        SELECT * FROM tmp_wave74_balances WHERE branch_id = v_branch.id ORDER BY src_code
      LOOP
        IF v_row.src_code = 'MZ-132' AND ABS(v_row.net_foreign) > 0 THEN
          v_line_curr := 'YER';
          v_line_rate := ROUND(ABS(v_row.net_sar) / ABS(v_row.net_foreign), 6);
          v_line_foreign := ROUND(ABS(v_row.net_foreign), 2);
        ELSE
          v_line_curr := 'SAR';
          v_line_rate := 1;
          v_line_foreign := NULL;
        END IF;

        IF v_row.net_sar > 0 THEN
          INSERT INTO public.journal_entry_lines (
            journal_entry_id, account_id, company_id, branch_id,
            debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description
          ) VALUES
            (v_je_id, v_row.dst_id, v_company_id, v_branch.id,
             ROUND(v_row.net_sar, 4), 0, v_line_foreign, v_line_curr, v_line_rate,
             'نقل رصيد من ' || v_row.src_code || ' إلى الحساب الموحد ' || v_row.dst_code),
            (v_je_id, v_row.src_id, v_company_id, v_branch.id,
             0, ROUND(v_row.net_sar, 4), v_line_foreign, v_line_curr, v_line_rate,
             'تصفير رصيد ' || v_row.src_code || ' بعد التوحيد (Wave 74)');
        ELSE
          INSERT INTO public.journal_entry_lines (
            journal_entry_id, account_id, company_id, branch_id,
            debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description
          ) VALUES
            (v_je_id, v_row.src_id, v_company_id, v_branch.id,
             ROUND(ABS(v_row.net_sar), 4), 0, v_line_foreign, v_line_curr, v_line_rate,
             'تصفير رصيد ' || v_row.src_code || ' بعد التوحيد (Wave 74)'),
            (v_je_id, v_row.dst_id, v_company_id, v_branch.id,
             0, ROUND(ABS(v_row.net_sar), 4), v_line_foreign, v_line_curr, v_line_rate,
             'نقل رصيد من ' || v_row.src_code || ' إلى الحساب الموحد ' || v_row.dst_code);
        END IF;
      END LOOP;

      UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
    END LOOP;
  END IF;

  -- E. Deactivate all non-unified cashboxes & accounts
  UPDATE public.cashboxes
  SET is_active = false,
      updated_at = now()
  WHERE company_id = v_company_id
    AND account_id NOT IN (v_acc_yer, v_acc_sar);

  UPDATE public.accounts
  SET is_active = false,
      updated_at = now()
  WHERE company_id = v_company_id
    AND code IN (
      '101001', '101002', '101003', '101004', '101005', '101008', '101009', '101010',
      'MZ-132', 'MZ-134', 'MZ-135', 'MZ-140'
    );

  -- F. Deactivate duplicate/OMR/misplaced exchange companies & accounts
  UPDATE public.exchange_companies ec
  SET is_active = false,
      updated_at = now()
  FROM public.accounts a
  WHERE ec.account_id = a.id
    AND ec.company_id = v_company_id
    AND a.code IN (
      '103001', '103002', '103004', '103005', '103007',
      '103022', '103023', '103024', '103025', '103026', '103027', '103028',
      '103029', '103030', '103031',
      'MZ-139', 'MZ-141', 'MZ-143', 'MZ-144', 'MZ-145'
    );

  UPDATE public.accounts
  SET is_active = false,
      updated_at = now()
  WHERE company_id = v_company_id
    AND code IN (
      '103001', '103002', '103004', '103005', '103007',
      '103022', '103023', '103024', '103025', '103026', '103027', '103028',
      '103029', '103030', '103031',
      'MZ-139', 'MZ-141', 'MZ-143', 'MZ-144', 'MZ-145'
    );
END $$;

COMMIT;
