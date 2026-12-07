-- =============================================================================
-- Wave 84: Official Reclassification Journal Entry (Step 2)
-- Closes all 20 frozen non-external party balances (inter_branch, owner_current,
-- internal_expense, freight_office) in AR/AP per currency to 0.00 and transfers
-- them to official COA accounts (3300, 2215010002, 3211020023, 3211020021).
-- Idempotent, 100% balanced, preserves all historical audit trail.
-- =============================================================================

DO $$
DECLARE
  v_company_id        uuid;
  v_main_branch_id    uuid;
  v_fiscal_year_id    uuid;
  v_je_id             uuid;
  v_entry_number      bigint;
  v_acct_1100         uuid;
  v_acct_2100         uuid;
  v_acct_interbranch  uuid;
  v_acct_owner        uuid;
  v_acct_freight      uuid;
  v_acct_rent         uuid;
  v_party_rec         record;
  v_curr_rec          record;
  v_party_acct_id     uuid;
  v_offset_acct_id    uuid;
  v_base_amt          numeric(14,2);
  v_rem_base          numeric(14,2);
  v_curr_count        integer;
  v_curr_idx          integer;
  v_fx_rate           numeric(14,6);
  v_total_dr          numeric(14,2);
  v_total_cr          numeric(14,2);
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN RETURN; END IF;

  -- Idempotency guard: never double-post
  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND reference_type = 'interbranch_reclassification'
      AND description LIKE '%الموجة 84%'
      AND deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;

  SELECT COALESCE(MAX(entry_number), 0) + 1 INTO v_entry_number
  FROM public.journal_entries
  WHERE company_id = v_company_id;

  SELECT id INTO v_main_branch_id
  FROM public.branches WHERE company_id = v_company_id AND is_main = true LIMIT 1;

  SELECT id INTO v_fiscal_year_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id AND is_closed = false
  ORDER BY start_date DESC
  LIMIT 1;

  SELECT id INTO v_acct_1100 FROM public.accounts WHERE company_id = v_company_id AND code = '1100' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acct_2100 FROM public.accounts WHERE company_id = v_company_id AND code = '2100' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acct_interbranch FROM public.accounts WHERE company_id = v_company_id AND code = '3300' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acct_owner FROM public.accounts WHERE company_id = v_company_id AND code = '2215010002' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acct_freight FROM public.accounts WHERE company_id = v_company_id AND code = '3211020023' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acct_rent FROM public.accounts WHERE company_id = v_company_id AND code = '3211020021' AND deleted_at IS NULL LIMIT 1;

  IF v_acct_interbranch IS NULL OR v_acct_owner IS NULL OR v_acct_freight IS NULL OR v_acct_rent IS NULL THEN
    RAISE EXCEPTION 'Missing official reclassification accounts (3300 / 2215010002 / 3211020023 / 3211020021)';
  END IF;

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_number, entry_date,
    description, reference_type, status
  )
  VALUES (
    v_company_id,
    v_main_branch_id,
    v_fiscal_year_id,
    v_entry_number,
    CURRENT_DATE,
    'قيد تسوية وإقفال أرصدة الفروع الداخلية وحسابات المالك والنقل والإيجارات (الموجة 84)',
    'interbranch_reclassification',
    'draft'
  )
  RETURNING id INTO v_je_id;

  FOR v_party_rec IN
    SELECT p.id, p.name, p.type, p.party_category, COALESCE(p.branch_id, v_main_branch_id) AS branch_id,
           ROUND(pb.balance, 2) AS total_base_bal
    FROM public.parties p
    JOIN public.party_balances pb ON pb.party_id = p.id AND pb.company_id = p.company_id
    WHERE p.company_id = v_company_id
      AND p.deleted_at IS NULL
      AND p.party_category <> 'external'
      AND ABS(pb.balance) > 0.001
    ORDER BY p.party_category, p.name
  LOOP
    -- Resolve the party's primary AR/AP GL account
    SELECT jel.account_id INTO v_party_acct_id
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id AND je.status = 'posted' AND je.deleted_at IS NULL
    JOIN public.accounts a ON a.id = jel.account_id
    WHERE jel.party_id = v_party_rec.id
      AND jel.deleted_at IS NULL
      AND (a.code IN ('1100', '2100') OR a.code LIKE 'MZ-121%')
    GROUP BY jel.account_id
    ORDER BY ABS(SUM(jel.debit_amount - jel.credit_amount)) DESC
    LIMIT 1;

    IF v_party_acct_id IS NULL THEN
      v_party_acct_id := CASE WHEN v_party_rec.type = 'supplier' THEN v_acct_2100 ELSE v_acct_1100 END;
    END IF;

    v_offset_acct_id := CASE v_party_rec.party_category
      WHEN 'inter_branch' THEN v_acct_interbranch
      WHEN 'owner_current' THEN v_acct_owner
      WHEN 'freight_office' THEN v_acct_freight
      WHEN 'internal_expense' THEN v_acct_rent
      ELSE v_acct_interbranch
    END;

    SELECT COUNT(*) INTO v_curr_count
    FROM public.party_balances_by_currency pbc
    WHERE pbc.company_id = v_company_id
      AND pbc.party_id = v_party_rec.id
      AND ABS(pbc.balance) > 0.001;

    v_rem_base := v_party_rec.total_base_bal;
    v_curr_idx := 0;

    IF v_curr_count = 0 THEN
      -- Fallback single SAR line matching total_base_bal
      v_base_amt := ABS(v_party_rec.total_base_bal);
      INSERT INTO public.journal_entry_lines (
        company_id, journal_entry_id, account_id, branch_id, party_id,
        debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
      ) VALUES (
        v_company_id, v_je_id, v_party_acct_id, v_party_rec.branch_id, v_party_rec.id,
        CASE WHEN v_party_rec.total_base_bal < 0 THEN v_base_amt ELSE 0 END,
        CASE WHEN v_party_rec.total_base_bal > 0 THEN v_base_amt ELSE 0 END,
        'SAR', v_base_amt, 1,
        'إقفال رصيد حساب داخلي مجمد: ' || v_party_rec.name
      );
      INSERT INTO public.journal_entry_lines (
        company_id, journal_entry_id, account_id, branch_id, party_id,
        debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
      ) VALUES (
        v_company_id, v_je_id, v_offset_acct_id, v_party_rec.branch_id, NULL,
        CASE WHEN v_party_rec.total_base_bal > 0 THEN v_base_amt ELSE 0 END,
        CASE WHEN v_party_rec.total_base_bal < 0 THEN v_base_amt ELSE 0 END,
        'SAR', v_base_amt, 1,
        'تسوية إعادة تصنيف (' || v_party_rec.party_category || '): ' || v_party_rec.name
      );
    ELSE
      FOR v_curr_rec IN
        SELECT pbc.currency_code, ROUND(pbc.balance, 2) AS curr_bal
        FROM public.party_balances_by_currency pbc
        WHERE pbc.company_id = v_company_id
          AND pbc.party_id = v_party_rec.id
          AND ABS(pbc.balance) > 0.001
        ORDER BY (pbc.currency_code = 'SAR') DESC, ABS(pbc.balance) DESC
      LOOP
        v_curr_idx := v_curr_idx + 1;
        IF v_curr_idx = v_curr_count THEN
          -- Last currency bucket absorbs exact remaining base balance so pb.balance hits 0.00 exactly
          v_base_amt := v_rem_base;
        ELSIF upper(v_curr_rec.currency_code) = 'SAR' THEN
          v_base_amt := v_curr_rec.curr_bal;
          v_rem_base := ROUND(v_rem_base - v_base_amt, 2);
        ELSE
          SELECT COALESCE(er.rate_to_base, 1) INTO v_fx_rate
          FROM public.exchange_rates er
          WHERE er.company_id = v_company_id AND upper(er.currency_code) = upper(v_curr_rec.currency_code)
          ORDER BY er.effective_date DESC, er.created_at DESC LIMIT 1;
          v_base_amt := ROUND(public.fn_to_base_amount(v_curr_rec.currency_code, v_curr_rec.curr_bal, COALESCE(v_fx_rate, 1), 'SAR'), 2);
          v_rem_base := ROUND(v_rem_base - v_base_amt, 2);
        END IF;

        -- Compute effective exchange rate for foreign_amount consistency
        v_fx_rate := CASE
          WHEN upper(v_curr_rec.currency_code) = 'SAR' THEN 1
          WHEN ABS(v_base_amt) > 0.001 THEN ROUND(ABS(v_curr_rec.curr_bal) / ABS(v_base_amt), 6)
          ELSE 1
        END;

        -- Line 1: Close party AR/AP balance (with party_id)
        INSERT INTO public.journal_entry_lines (
          company_id, journal_entry_id, account_id, branch_id, party_id,
          debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
        ) VALUES (
          v_company_id, v_je_id, v_party_acct_id, v_party_rec.branch_id, v_party_rec.id,
          CASE WHEN v_base_amt < 0 THEN ABS(v_base_amt) ELSE 0 END,
          CASE WHEN v_base_amt > 0 THEN ABS(v_base_amt) ELSE 0 END,
          v_curr_rec.currency_code,
          ABS(v_curr_rec.curr_bal),
          v_fx_rate,
          'إقفال رصيد حساب داخلي مجمد (' || v_curr_rec.currency_code || '): ' || v_party_rec.name
        );

        -- Line 2: Reclassify to official COA account (party_id = NULL)
        INSERT INTO public.journal_entry_lines (
          company_id, journal_entry_id, account_id, branch_id, party_id,
          debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
        ) VALUES (
          v_company_id, v_je_id, v_offset_acct_id, v_party_rec.branch_id, NULL,
          CASE WHEN v_base_amt > 0 THEN ABS(v_base_amt) ELSE 0 END,
          CASE WHEN v_base_amt < 0 THEN ABS(v_base_amt) ELSE 0 END,
          'SAR',
          ABS(v_base_amt),
          1,
          'تسوية إعادة تصنيف (' || v_party_rec.party_category || '): ' || v_party_rec.name
        );
      END LOOP;
    END IF;
  END LOOP;

  -- Strict Double-Entry Balance Verification
  SELECT ROUND(SUM(debit_amount), 2), ROUND(SUM(credit_amount), 2)
  INTO v_total_dr, v_total_cr
  FROM public.journal_entry_lines
  WHERE journal_entry_id = v_je_id;

  IF v_total_dr IS DISTINCT FROM v_total_cr THEN
    RAISE EXCEPTION 'Unbalanced reclassification JE: DR=% vs CR=%', v_total_dr, v_total_cr;
  END IF;

  -- Post through the official journal posting guard
  PERFORM set_config('app.rpc_authorized', 'true', true);
  UPDATE public.journal_entries
  SET status = 'posted'
  WHERE id = v_je_id;
END $$;
