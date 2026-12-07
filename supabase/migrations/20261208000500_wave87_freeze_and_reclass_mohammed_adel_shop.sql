-- =============================================================================
-- Wave 87: Freeze & Reclassify 'محمد عادل - المحل' to Inter-Branch (3300)
-- Tags party 250e209a-f02b-4752-968f-0eb9c48c9e8d as inter_branch/blocked,
-- closes its per-currency AR/AP balance to 0.00, and transfers it to 3300
-- ('جاري الفروع'). Idempotent and 100% balanced.
-- =============================================================================

DO $$
DECLARE
  v_company_id        uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_party_id          uuid := '250e209a-f02b-4752-968f-0eb9c48c9e8d';
  v_main_branch_id    uuid;
  v_party_branch_id   uuid;
  v_party_name        text;
  v_fiscal_year_id    uuid;
  v_acct_1100         uuid;
  v_acct_interbranch  uuid;
  v_party_acct_id     uuid;
  v_je_id             uuid;
  v_entry_number      bigint;
  v_total_base_bal    numeric(14,2);
  v_rem_base          numeric(14,2);
  v_base_amt          numeric(14,2);
  v_curr_count        integer;
  v_curr_idx          integer := 0;
  v_curr_rec          record;
  v_fx_rate           numeric(14,6);
  v_total_dr          numeric(14,2);
  v_total_cr          numeric(14,2);
BEGIN
  -- 1. Tag & freeze as inter_branch
  UPDATE public.parties
  SET
    party_category = 'inter_branch',
    status = 'blocked',
    is_collectible = false,
    updated_at = NOW()
  WHERE id = v_party_id
    AND company_id = v_company_id
    AND deleted_at IS NULL
  RETURNING name, branch_id INTO v_party_name, v_party_branch_id;

  IF v_party_name IS NULL THEN RETURN; END IF;

  -- Idempotency guard
  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND reference_type = 'interbranch_reclassification'
      AND description LIKE '%الموجة 87%'
      AND deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;

  SELECT ROUND(COALESCE(pb.balance, 0), 2) INTO v_total_base_bal
  FROM public.party_balances pb
  WHERE pb.company_id = v_company_id AND pb.party_id = v_party_id;

  IF v_total_base_bal IS NULL OR ABS(v_total_base_bal) <= 0.001 THEN
    RETURN;
  END IF;

  SELECT id INTO v_main_branch_id
  FROM public.branches WHERE company_id = v_company_id AND is_main = true LIMIT 1;

  v_party_branch_id := COALESCE(v_party_branch_id, v_main_branch_id);

  SELECT id INTO v_fiscal_year_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id AND is_closed = false
  ORDER BY start_date DESC LIMIT 1;

  SELECT id INTO v_acct_1100 FROM public.accounts WHERE company_id = v_company_id AND code = '1100' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acct_interbranch FROM public.accounts WHERE company_id = v_company_id AND code = '3300' AND deleted_at IS NULL LIMIT 1;

  -- Resolve party's primary AR/AP account
  SELECT jel.account_id INTO v_party_acct_id
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id AND je.status = 'posted' AND je.deleted_at IS NULL
  JOIN public.accounts a ON a.id = jel.account_id
  WHERE jel.party_id = v_party_id
    AND jel.deleted_at IS NULL
    AND (a.code IN ('1100', '2100') OR a.code LIKE 'MZ-121%')
  GROUP BY jel.account_id
  ORDER BY ABS(SUM(jel.debit_amount - jel.credit_amount)) DESC
  LIMIT 1;

  v_party_acct_id := COALESCE(v_party_acct_id, v_acct_1100);

  SELECT COALESCE(MAX(entry_number), 0) + 1 INTO v_entry_number
  FROM public.journal_entries WHERE company_id = v_company_id;

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_number, entry_date,
    description, reference_type, status
  ) VALUES (
    v_company_id, v_main_branch_id, v_fiscal_year_id, v_entry_number, CURRENT_DATE,
    'قيد تسوية وإقفال حساب فرع داخلي قديم (محمد عادل - المحل) إلى جاري الفروع 3300 (الموجة 87)',
    'interbranch_reclassification', 'draft'
  ) RETURNING id INTO v_je_id;

  SELECT COUNT(*) INTO v_curr_count
  FROM public.party_balances_by_currency pbc
  WHERE pbc.company_id = v_company_id AND pbc.party_id = v_party_id AND ABS(pbc.balance) > 0.001;

  v_rem_base := v_total_base_bal;

  IF v_curr_count = 0 THEN
    v_base_amt := ABS(v_total_base_bal);
    INSERT INTO public.journal_entry_lines (
      company_id, journal_entry_id, account_id, branch_id, party_id,
      debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
    ) VALUES (
      v_company_id, v_je_id, v_party_acct_id, v_party_branch_id, v_party_id,
      CASE WHEN v_total_base_bal < 0 THEN v_base_amt ELSE 0 END,
      CASE WHEN v_total_base_bal > 0 THEN v_base_amt ELSE 0 END,
      'SAR', v_base_amt, 1, 'إقفال رصيد حساب فرع داخلي: ' || v_party_name
    );
    INSERT INTO public.journal_entry_lines (
      company_id, journal_entry_id, account_id, branch_id, party_id,
      debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
    ) VALUES (
      v_company_id, v_je_id, v_acct_interbranch, v_party_branch_id, NULL,
      CASE WHEN v_total_base_bal > 0 THEN v_base_amt ELSE 0 END,
      CASE WHEN v_total_base_bal < 0 THEN v_base_amt ELSE 0 END,
      'SAR', v_base_amt, 1, 'تسوية إعادة تصنيف (inter_branch): ' || v_party_name
    );
  ELSE
    FOR v_curr_rec IN
      SELECT pbc.currency_code, ROUND(pbc.balance, 2) AS curr_bal
      FROM public.party_balances_by_currency pbc
      WHERE pbc.company_id = v_company_id AND pbc.party_id = v_party_id AND ABS(pbc.balance) > 0.001
      ORDER BY (pbc.currency_code = 'SAR') DESC, ABS(pbc.balance) DESC
    LOOP
      v_curr_idx := v_curr_idx + 1;
      IF v_curr_idx = v_curr_count THEN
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

      v_fx_rate := CASE
        WHEN upper(v_curr_rec.currency_code) = 'SAR' THEN 1
        WHEN ABS(v_base_amt) > 0.001 THEN ROUND(ABS(v_curr_rec.curr_bal) / ABS(v_base_amt), 6)
        ELSE 1
      END;

      INSERT INTO public.journal_entry_lines (
        company_id, journal_entry_id, account_id, branch_id, party_id,
        debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
      ) VALUES (
        v_company_id, v_je_id, v_party_acct_id, v_party_branch_id, v_party_id,
        CASE WHEN v_base_amt < 0 THEN ABS(v_base_amt) ELSE 0 END,
        CASE WHEN v_base_amt > 0 THEN ABS(v_base_amt) ELSE 0 END,
        v_curr_rec.currency_code, ABS(v_curr_rec.curr_bal), v_fx_rate,
        'إقفال رصيد حساب فرع داخلي (' || v_curr_rec.currency_code || '): ' || v_party_name
      );

      INSERT INTO public.journal_entry_lines (
        company_id, journal_entry_id, account_id, branch_id, party_id,
        debit_amount, credit_amount, currency_code, foreign_amount, exchange_rate, description
      ) VALUES (
        v_company_id, v_je_id, v_acct_interbranch, v_party_branch_id, NULL,
        CASE WHEN v_base_amt > 0 THEN ABS(v_base_amt) ELSE 0 END,
        CASE WHEN v_base_amt < 0 THEN ABS(v_base_amt) ELSE 0 END,
        'SAR', ABS(v_base_amt), 1,
        'تسوية إعادة تصنيف (inter_branch): ' || v_party_name
      );
    END LOOP;
  END IF;

  SELECT ROUND(SUM(debit_amount), 2), ROUND(SUM(credit_amount), 2)
  INTO v_total_dr, v_total_cr
  FROM public.journal_entry_lines WHERE journal_entry_id = v_je_id;

  IF v_total_dr IS DISTINCT FROM v_total_cr THEN
    RAISE EXCEPTION 'Unbalanced Wave 87 JE: DR=% vs CR=%', v_total_dr, v_total_cr;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
END $$;
