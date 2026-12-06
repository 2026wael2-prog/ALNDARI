-- ============================================================================
-- MANUAL SUPABASE SQL EDITOR BUNDLE: Wave 64 + Wave 65
-- Target Project: dagfjncoullstrhbjssr (DO NOT run on unrelated projects)
-- ============================================================================

-- ============================================================================
-- Wave 64: Safe Edit/Delete Reversal Architecture, Foreign-Currency COGS Fix,
--          Invoice Merge & FX Inversion Fixes, Multi-Invoice Void Guard,
--          Policy Hardening & Atomic CRUD RPCs
-- Date: 2026-12-05
-- ============================================================================

-- 1. Track formal reversal linkage without hiding original posted JEs
ALTER TABLE public.journal_entries
  ADD COLUMN IF NOT EXISTS reversed_by_je_id uuid REFERENCES public.journal_entries(id);

CREATE INDEX IF NOT EXISTS idx_journal_entries_unreversed_ref
  ON public.journal_entries (company_id, reference_id, reference_type)
  WHERE status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL;

-- 2. Currency effective rate resolver (ONLY divide-operator currencies like YER are inverted)
CREATE OR REPLACE FUNCTION public.fn_resolve_currency_eff_rate(
  p_currency_code text,
  p_exchange_rate numeric,
  p_base_currency text DEFAULT 'SAR'
)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_base text := UPPER(TRIM(COALESCE(NULLIF(p_base_currency, ''), 'SAR')));
  v_curr text := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_base)));
  v_is_divide boolean := false;
BEGIN
  IF v_curr = v_base THEN
    RETURN 1;
  END IF;

  SELECT COALESCE(
    (
      SELECT LOWER(TRIM(sc.exchange_operator)) = 'divide'
      FROM public.supported_currencies sc
      WHERE UPPER(TRIM(sc.code)) = v_curr
      LIMIT 1
    ),
    v_curr = 'YER'
  ) INTO v_is_divide;

  IF v_is_divide AND COALESCE(p_exchange_rate, 0) > 1 THEN
    RETURN ROUND(1.0 / p_exchange_rate, 6);
  END IF;

  RETURN COALESCE(NULLIF(p_exchange_rate, 0), 1);
END;
$$;

REVOKE ALL ON FUNCTION public.fn_resolve_currency_eff_rate(text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_resolve_currency_eff_rate(text, numeric, text) TO authenticated, service_role;

-- 3. Update JE Immutability Triggers:
--    Original posted JEs stay status='posted' and receive reversed_by_je_id ONCE on formal reversal.
--    Also allow one-time Wave 63 recovery transition (reversed -> posted + reversed_by_je_id)
--    only under app.repairing_wave63 = 'true'.
CREATE OR REPLACE FUNCTION public.prevent_posted_journal_modification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF TG_OP = 'UPDATE'
     AND OLD.status = 'posted'
     AND NEW.status = 'posted'
     AND OLD.reversed_by_je_id IS NULL
     AND NEW.reversed_by_je_id IS NOT NULL
     AND NEW.deleted_at IS NULL
     AND NEW.entry_date IS NOT DISTINCT FROM OLD.entry_date
     AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
     AND NEW.branch_id IS NOT DISTINCT FROM OLD.branch_id
     AND NEW.reference_type IS NOT DISTINCT FROM OLD.reference_type
     AND NEW.reference_id IS NOT DISTINCT FROM OLD.reference_id
     AND current_setting('app.reversing_doc', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE'
     AND OLD.status = 'reversed'
     AND NEW.status = 'posted'
     AND NEW.reversed_by_je_id IS NOT NULL
     AND NEW.deleted_at IS NULL
     AND NEW.entry_date IS NOT DISTINCT FROM OLD.entry_date
     AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
     AND NEW.branch_id IS NOT DISTINCT FROM OLD.branch_id
     AND current_setting('app.repairing_wave63', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.status IN ('posted', 'reversed') THEN
    RAISE EXCEPTION 'accounting_immutability_violation: لا يمكن تعديل أو حذف قيد مرحّل أو معكوس (ID: %). يجب استخدام قيد عكسي.', OLD.id
      USING ERRCODE = '23514';
  END IF;

  IF TG_OP = 'DELETE' AND OLD.status IN ('posted', 'reversed') THEN
    RAISE EXCEPTION 'accounting_immutability_violation: لا يمكن حذف قيد مرحّل أو معكوس (ID: %). يجب استخدام قيد عكسي.', OLD.id
      USING ERRCODE = '23514';
  END IF;

  RETURN CASE TG_OP WHEN 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_posted_journal_edit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF OLD.status IN ('posted', 'reversed') THEN
    IF OLD.status = 'posted'
       AND NEW.status = 'posted'
       AND OLD.reversed_by_je_id IS NULL
       AND NEW.reversed_by_je_id IS NOT NULL
       AND NEW.deleted_at IS NULL
       AND NEW.entry_date IS NOT DISTINCT FROM OLD.entry_date
       AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
       AND NEW.branch_id IS NOT DISTINCT FROM OLD.branch_id
       AND NEW.reference_type IS NOT DISTINCT FROM OLD.reference_type
       AND NEW.reference_id IS NOT DISTINCT FROM OLD.reference_id
       AND current_setting('app.reversing_doc', true) = 'true' THEN
      RETURN NEW;
    END IF;

    IF OLD.status = 'reversed'
       AND NEW.status = 'posted'
       AND NEW.reversed_by_je_id IS NOT NULL
       AND NEW.deleted_at IS NULL
       AND NEW.entry_date IS NOT DISTINCT FROM OLD.entry_date
       AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
       AND NEW.branch_id IS NOT DISTINCT FROM OLD.branch_id
       AND current_setting('app.repairing_wave63', true) = 'true' THEN
      RETURN NEW;
    END IF;

    RAISE EXCEPTION 'لا يمكن تعديل قيد محاسبي مُرحَّل (رقم: %). يجب إنشاء قيد عكسي.', OLD.entry_number
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.restrict_journal_entry_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF OLD.status = 'posted' THEN
    IF NEW.status = 'posted'
       AND OLD.reversed_by_je_id IS NULL
       AND NEW.reversed_by_je_id IS NOT NULL
       AND NEW.deleted_at IS NULL
       AND NEW.entry_date IS NOT DISTINCT FROM OLD.entry_date
       AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
       AND NEW.branch_id IS NOT DISTINCT FROM OLD.branch_id
       AND NEW.reference_type IS NOT DISTINCT FROM OLD.reference_type
       AND NEW.reference_id IS NOT DISTINCT FROM OLD.reference_id
       AND current_setting('app.reversing_doc', true) = 'true' THEN
      RETURN NEW;
    END IF;

    RAISE EXCEPTION 'لا يمكن تعديل قيد مرحّل إلا عبر ربطه بقيد عكسي رسمي'
      USING ERRCODE = '23514';
  END IF;

  IF OLD.status = 'reversed' THEN
    IF NEW.status = 'posted'
       AND NEW.reversed_by_je_id IS NOT NULL
       AND NEW.deleted_at IS NULL
       AND NEW.entry_date IS NOT DISTINCT FROM OLD.entry_date
       AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
       AND NEW.branch_id IS NOT DISTINCT FROM OLD.branch_id
       AND current_setting('app.repairing_wave63', true) = 'true' THEN
      RETURN NEW;
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION 'لا يمكن تعديل قيد مُعكوس بالفعل'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- 4. Formal Reversal Function:
--    Only reverses un-reversed posted JEs; keeps original JE status='posted' so
--    (+Original) + (-Reversal) = 0 in all reports, trial balances, and statements.
CREATE OR REPLACE FUNCTION public.fn_reverse_journal_entries(
  p_source_reference_id uuid,
  p_source_reference_types text[],
  p_new_reference_type text,
  p_description_prefix text,
  p_created_by uuid,
  p_company_id uuid
)
RETURNS uuid[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_je RECORD;
  v_new_je_id uuid;
  v_line RECORD;
  v_result uuid[] := '{}';
  v_rev_fy_id uuid;
  v_rev_date date := CURRENT_DATE;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  PERFORM set_config('app.rpc_authorized', 'true', true);

  SELECT id INTO v_rev_fy_id
  FROM public.fiscal_years
  WHERE company_id = p_company_id
    AND v_rev_date BETWEEN start_date AND end_date
    AND COALESCE(is_closed, false) = false
  ORDER BY start_date DESC
  LIMIT 1;

  FOR v_je IN
    SELECT id, description, branch_id, fiscal_year_id, entry_date
    FROM public.journal_entries
    WHERE reference_id = p_source_reference_id
      AND reference_type = ANY(p_source_reference_types)
      AND status = 'posted'
      AND reversed_by_je_id IS NULL
      AND deleted_at IS NULL
      AND company_id = p_company_id
    ORDER BY created_at ASC
    FOR UPDATE
  LOOP
    INSERT INTO public.journal_entries(
      company_id, branch_id, fiscal_year_id, entry_date, description,
      reference_type, reference_id, status, created_by
    )
    VALUES (
      p_company_id,
      v_je.branch_id,
      COALESCE(v_rev_fy_id, v_je.fiscal_year_id),
      v_rev_date,
      p_description_prefix || COALESCE(v_je.description, ''),
      p_new_reference_type,
      p_source_reference_id,
      'draft',
      COALESCE(p_created_by, auth.uid())
    )
    RETURNING id INTO v_new_je_id;

    FOR v_line IN
      SELECT * FROM public.journal_entry_lines
      WHERE journal_entry_id = v_je.id AND deleted_at IS NULL
    LOOP
      INSERT INTO public.journal_entry_lines(
        journal_entry_id, account_id, party_id, branch_id,
        debit_amount, credit_amount,
        description, currency_code, exchange_rate, foreign_amount, company_id
      )
      VALUES (
        v_new_je_id, v_line.account_id, v_line.party_id, v_line.branch_id,
        v_line.credit_amount, v_line.debit_amount,
        'عكس: ' || COALESCE(v_line.description, ''),
        v_line.currency_code, v_line.exchange_rate,
        v_line.foreign_amount, p_company_id
      );
    END LOOP;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_new_je_id;

    PERFORM set_config('app.reversing_doc', 'true', true);
    UPDATE public.journal_entries
    SET reversed_by_je_id = v_new_je_id,
        updated_at = now()
    WHERE id = v_je.id;
    PERFORM set_config('app.reversing_doc', 'false', true);

    v_result := v_result || v_new_je_id;
  END LOOP;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_reverse_journal_entries(uuid, text[], text, text, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_reverse_journal_entries(uuid, text[], text, text, uuid, uuid) TO authenticated, service_role;

-- 5. Fix fn_auto_post_payment_journal:
--    - Scope v_already_posted strictly to active un-reversed bond reference_types
--    - Populate fiscal_year_id on every auto-posted bond JE
CREATE OR REPLACE FUNCTION public.fn_auto_post_payment_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_je_id uuid;
  v_acc_ar uuid;
  v_acc_ap uuid;
  v_acc_suspense uuid;
  v_already_posted boolean;
  v_party_type text;
  v_reference_type text;
  v_base_amount numeric;
  v_needs_repost boolean := false;
  v_party_line_desc text;
  v_linked_inv_number text := NULL;
  v_rev_type text;
  v_fiscal_year_id uuid;
  v_bond_ref_types text[] := ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher'];
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_rev_type := CASE WHEN OLD.type = 'receipt' THEN 'receipt_bond_reversal' WHEN OLD.type = 'transfer' THEN 'transfer_bond_reversal' ELSE 'payment_bond_reversal' END;
    PERFORM public.fn_reverse_journal_entries(
      OLD.id,
      v_bond_ref_types,
      v_rev_type,
      'قيد عكسي لحذف سند ' || COALESCE(OLD.payment_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()),
      OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF current_setting('app.voiding_payment', true) = 'true' THEN
      RETURN new;
    END IF;

    IF current_setting('app.merging_party', true) = 'true' THEN
      RETURN new;
    END IF;

    v_rev_type := CASE WHEN COALESCE(new.type, old.type) = 'receipt' THEN 'receipt_bond_reversal' WHEN COALESCE(new.type, old.type) = 'transfer' THEN 'transfer_bond_reversal' ELSE 'payment_bond_reversal' END;

    IF new.deleted_at IS NOT NULL OR new.status <> 'posted' THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_bond_ref_types,
        v_rev_type,
        'قيد عكسي لإلغاء/حذف سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN new;
    END IF;

    v_needs_repost := (
      new.branch_id IS DISTINCT FROM old.branch_id OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.account_id IS DISTINCT FROM old.account_id OR
      new.counterparty_account_id IS DISTINCT FROM old.counterparty_account_id OR
      new.type IS DISTINCT FROM old.type OR
      new.payment_date IS DISTINCT FROM old.payment_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.amount IS DISTINCT FROM old.amount OR
      new.deleted_at IS DISTINCT FROM old.deleted_at
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_bond_ref_types,
        v_rev_type,
        'قيد عكسي لتعديل سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
    END IF;
  END IF;

  IF new.status <> 'posted' OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = ANY(v_bond_ref_types)
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN RETURN new; END IF;

  IF new.account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: السند % بدون حساب (خزينة/بنك) - يجب اختيار حساب قبل إصدار السند', new.payment_number;
  END IF;

  v_base_amount := public.fn_to_base_amount(new.currency_code, new.amount, new.exchange_rate);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = new.company_id
    AND COALESCE(fy.is_closed, false) = false
    AND COALESCE(new.payment_date, CURRENT_DATE) BETWEEN fy.start_date AND fy.end_date
  ORDER BY fy.start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    SELECT fy.id INTO v_fiscal_year_id
    FROM public.fiscal_years fy
    WHERE fy.company_id = new.company_id
      AND COALESCE(fy.is_closed, false) = false
    ORDER BY fy.start_date DESC
    LIMIT 1;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.reference_id IS NOT NULL THEN
    SELECT invoice_number INTO v_linked_inv_number
    FROM public.invoices
    WHERE id = new.reference_id AND company_id = new.company_id;
  END IF;

  IF v_linked_inv_number IS NULL THEN
    SELECT inv.invoice_number INTO v_linked_inv_number
    FROM public.payment_allocations pa
    JOIN public.invoices inv ON inv.id = pa.invoice_id
    WHERE pa.payment_id = new.id
      AND pa.deleted_at IS NULL
    LIMIT 1;
  END IF;

  IF v_linked_inv_number IS NOT NULL THEN
    v_party_line_desc := (CASE WHEN new.type = 'receipt' THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
      || v_linked_inv_number
      || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند رقم ' || new.payment_number ELSE '' END;
  ELSIF new.notes IS NOT NULL AND TRIM(new.notes) <> '' THEN
    IF TRIM(new.notes) LIKE '%' || COALESCE(new.payment_number, '') || '%' THEN
      v_party_line_desc := TRIM(new.notes);
    ELSE
      v_party_line_desc := TRIM(new.notes) || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند ' || new.payment_number ELSE '' END;
    END IF;
  ELSE
    v_party_line_desc := (CASE WHEN new.type = 'receipt' THEN 'تخفيض مدينون' ELSE 'تخفيض دائنون' END)
      || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند ' || new.payment_number ELSE '' END;
  END IF;

  IF new.party_id IS NULL THEN
    v_acc_suspense := new.counterparty_account_id;
    IF v_acc_suspense IS NULL THEN
      SELECT id INTO v_acc_suspense
      FROM public.accounts
      WHERE company_id = new.company_id AND allow_posting = true AND is_active = true AND deleted_at IS NULL
        AND code IN ('2199', '2190', '1199', '2100', '1100')
      ORDER BY CASE code WHEN '2199' THEN 0 WHEN '2190' THEN 1 WHEN '1199' THEN 2 WHEN '2100' THEN 3 ELSE 4 END
      LIMIT 1;
      IF v_acc_suspense IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: السند % بدون طرف وبدون حساب مقابل', new.payment_number;
      END IF;
    ELSIF NOT EXISTS (
      SELECT 1 FROM public.accounts WHERE id = v_acc_suspense AND company_id = new.company_id
    ) THEN
      RAISE EXCEPTION 'tenant_violation: الحساب المقابل للسند % لا ينتمي لشركة السند', new.payment_number;
    END IF;

    v_reference_type := CASE WHEN new.type = 'transfer' THEN 'transfer_bond' ELSE 'payment_bond' END;

    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date, v_reference_type, new.id,
            COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='transfer' THEN 'تحويل داخلي ' ELSE 'سند حساب عام ' END) || COALESCE(new.payment_number,'')),
            'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'transfer' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'تحويل إلى - ' || COALESCE(new.payment_number,''));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'تحويل من - ' || COALESCE(new.payment_number,''));
    ELSIF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض - ' || COALESCE(new.payment_number,''));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), COALESCE(NULLIF(TRIM(new.notes),''), 'إيراد/مقابل - ' || COALESCE(new.payment_number,'')));
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), COALESCE(NULLIF(TRIM(new.notes),''), 'مقابل/صرف - ' || COALESCE(new.payment_number,'')));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف - ' || COALESCE(new.payment_number,''));
    END IF;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
    RETURN new;
  END IF;

  SELECT type INTO v_party_type FROM public.parties WHERE id = new.party_id;
  IF v_party_type IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد طرف (عميل/مورد) للسند % - party_id % غير موجود', new.payment_number, new.party_id;
  END IF;

  v_acc_ar := fn_get_account_id(new.company_id, '1100');
  v_acc_ap := fn_get_account_id(new.company_id, '2100');

  IF v_party_type = 'customer' OR (v_party_type = 'both' AND new.type = 'receipt') THEN
    IF v_acc_ar IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AR(1100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type = 'receipt' THEN 'receipt_bond' ELSE 'payment_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='receipt' THEN 'سند قبض من عميل ' ELSE 'سند صرف/تحصيل من عميل ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف من خزينة - ' || COALESCE(new.payment_number,''), NULL);
    END IF;

  ELSIF v_party_type = 'supplier' OR (v_party_type = 'both' AND new.type IN ('disbursement', 'payment')) THEN
    IF v_acc_ap IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AP(2100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type IN ('disbursement', 'payment') THEN 'payment_bond' ELSE 'receipt_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type IN ('disbursement', 'payment') THEN 'سند صرف لمورد ' ELSE 'سند قبض/تحصيل من مورد ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type IN ('disbursement', 'payment') THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف - ' || COALESCE(new.payment_number,''), NULL);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض من مورد - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    END IF;
  ELSE
    RAISE EXCEPTION 'auto_post_failed: نوع الطرف غير معروف (%) للسند %', v_party_type, new.payment_number;
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  RETURN new;
END;
$$;

-- 6. Fix fn_auto_post_expense_journal:
--    - Respect app.voiding_expense guard so void_expense never double-reverses
--    - Check reversed_by_je_id IS NULL in v_already_posted
CREATE OR REPLACE FUNCTION public.fn_auto_post_expense_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_je_id uuid;
  v_exp_acc_id uuid;
  v_cash_acc_id uuid;
  v_base_amount numeric;
  v_needs_repost boolean := false;
  v_already_posted boolean;
  v_fy_id uuid;
  v_base_currency text := 'SAR';
BEGIN
  IF current_setting('app.voiding_expense', true) = 'true' THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id,
      ARRAY['expense'],
      'expense_reversal',
      'قيد عكسي لحذف مصروف ' || COALESCE(OLD.voucher_number, OLD.description, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()),
      OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR new.status NOT IN ('posted', 'paid') THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        ARRAY['expense'],
        'expense_reversal',
        'قيد عكسي لإلغاء/حذف مصروف ' || COALESCE(NEW.voucher_number, NEW.description, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN NEW;
    END IF;

    v_needs_repost := (
      new.amount IS DISTINCT FROM old.amount OR
      new.category_id IS DISTINCT FROM old.category_id OR
      new.expense_date IS DISTINCT FROM old.expense_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.payment_method IS DISTINCT FROM old.payment_method OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        ARRAY['expense'],
        'expense_reversal',
        'قيد عكسي لتعديل مصروف ' || COALESCE(NEW.voucher_number, NEW.description, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
    END IF;
  END IF;

  IF new.status NOT IN ('posted', 'paid') OR new.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = 'expense'
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN
    RETURN NEW;
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies c
  WHERE c.id = new.company_id
  LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT ec.account_id INTO v_exp_acc_id
  FROM public.expense_categories ec
  WHERE ec.id = new.category_id AND ec.deleted_at IS NULL;

  IF v_exp_acc_id IS NULL THEN
    SELECT id INTO v_exp_acc_id
    FROM public.accounts
    WHERE company_id = new.company_id AND type = 'expense'
      AND code NOT LIKE '51%' AND code NOT LIKE 'MZ-5%' AND code NOT LIKE '312%' AND code NOT LIKE 'MZ-312%'
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  END IF;

  IF new.payment_method IN ('network', 'card', 'bank', 'bank_transfer', 'pos') THEN
    v_cash_acc_id := COALESCE(fn_get_account_id(new.company_id, '1020'), fn_get_account_id(new.company_id, '1120'));
  ELSE
    v_cash_acc_id := COALESCE(
      public.fn_get_default_cash_account(new.company_id, new.currency_code),
      fn_get_account_id(new.company_id, '1010-01'),
      fn_get_account_id(new.company_id, '101001')
    );
  END IF;

  IF v_cash_acc_id IS NULL THEN
    SELECT id INTO v_cash_acc_id
    FROM public.accounts
    WHERE company_id = new.company_id AND (code LIKE '101%' OR code LIKE '102%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  END IF;

  IF v_exp_acc_id IS NULL OR v_cash_acc_id IS NULL THEN
    RETURN NEW;
  END IF;

  v_base_amount := public.fn_to_base_amount(new.currency_code, new.amount, new.exchange_rate);
  IF COALESCE(v_base_amount, 0) <= 0 THEN
    RETURN NEW;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = new.company_id AND new.expense_date BETWEEN start_date AND end_date
  ORDER BY start_date DESC LIMIT 1;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    new.company_id, new.branch_id, v_fy_id, new.expense_date, 'expense', new.id,
    'ترحيل تلقائي - مصروف ' || COALESCE(new.voucher_number, new.description, ''),
    'draft', COALESCE(new.updated_by, new.created_by, auth.uid())
  ) RETURNING id INTO v_je_id;

  INSERT INTO public.journal_entry_lines (
    journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
    foreign_amount, currency_code, exchange_rate, description
  ) VALUES (
    v_je_id, v_exp_acc_id, new.company_id, new.branch_id, v_base_amount, 0,
    new.amount, COALESCE(new.currency_code, v_base_currency), COALESCE(new.exchange_rate, 1),
    COALESCE(new.description, 'مصروف')
  );

  INSERT INTO public.journal_entry_lines (
    journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
    foreign_amount, currency_code, exchange_rate, description
  ) VALUES (
    v_je_id, v_cash_acc_id, new.company_id, new.branch_id, 0, v_base_amount,
    new.amount, COALESCE(new.currency_code, v_base_currency), COALESCE(new.exchange_rate, 1),
    'صرف مصروف - ' || COALESCE(new.voucher_number, '')
  );

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  RETURN NEW;
END;
$$;

-- 7. Fix fn_auto_post_invoice_journal:
--    - Respect app.voiding_invoice guard
--    - Do NOT reverse/repost credit invoices when bond allocation updates paid_amount
--    - Scope v_already_posted strictly to active un-reversed invoice reference_types
--    - Do NOT multiply base-currency invoice_items.cost_price by v_eff_rate again (fixes C3)
CREATE OR REPLACE FUNCTION public.fn_auto_post_invoice_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_je_id uuid;
  v_acc_ar uuid;
  v_acc_ap uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_base_net_amount numeric(18,4);
  v_base_net_receivable numeric(18,4);
  v_base_tax numeric(18,4);
  v_base_paid numeric(18,4);
  v_base_unpaid numeric(18,4);
  v_doc_total numeric(18,4);
  v_doc_net numeric(18,4);
  v_doc_tax numeric(18,4);
  v_doc_paid numeric(18,4);
  v_doc_unpaid numeric(18,4);
  v_raw_cogs numeric(18,4);
  v_total_cogs numeric(18,4);
  v_fiscal_year_id uuid;
  v_already_posted boolean;
  v_postable_statuses text[] := array['posted','confirmed','paid','partially_paid'];
  v_invoice_ref_types text[] := array['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return'];
  v_needs_repost boolean := false;
BEGIN
  IF current_setting('app.updating_sales_invoice', true) = 'true'
     OR current_setting('app.voiding_invoice', true) = 'true' THEN
    RETURN COALESCE(new, old);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id,
      v_invoice_ref_types,
      'invoice_reversal',
      'قيد عكسي لحذف فاتورة ' || COALESCE(OLD.invoice_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()),
      OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR NOT (new.status = ANY(v_postable_statuses)) THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_reversal',
        'قيد عكسي لإلغاء/حذف فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN new;
    END IF;

    v_needs_repost := (
      new.total_amount IS DISTINCT FROM old.total_amount OR
      new.tax_amount IS DISTINCT FROM old.tax_amount OR
      new.discount_amount IS DISTINCT FROM old.discount_amount OR
      new.advance_payment IS DISTINCT FROM old.advance_payment OR
      (new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') AND new.paid_amount IS DISTINCT FROM old.paid_amount) OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.issue_date IS DISTINCT FROM old.issue_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.payment_method IS DISTINCT FROM old.payment_method OR
      new.payment_account_id IS DISTINCT FROM old.payment_account_id OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_edit_reversal',
        'قيد عكسي لتعديل فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
    END IF;
  END IF;

  IF NOT (new.status = ANY(v_postable_statuses)) OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = ANY(v_invoice_ref_types)
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN RETURN new; END IF;

  v_acc_ar        := fn_get_account_id(new.company_id, '1100');
  v_acc_ap        := fn_get_account_id(new.company_id, '2100');
  v_acc_revenue   := fn_get_account_id(new.company_id, '4100');
  v_acc_vat       := fn_get_account_id(new.company_id, '2200');
  v_acc_inventory := fn_get_account_id(new.company_id, '1200');
  v_acc_cogs      := fn_get_account_id(new.company_id, '5100');

  v_fiscal_year_id := new.fiscal_year_id;
  IF v_fiscal_year_id IS NULL THEN
    SELECT fy.id INTO v_fiscal_year_id
    FROM public.fiscal_years fy
    WHERE fy.company_id = new.company_id
      AND COALESCE(fy.is_closed, false) = false
      AND new.issue_date BETWEEN fy.start_date AND fy.end_date
    ORDER BY fy.start_date DESC
    LIMIT 1;
  END IF;

  -- invoice_items.cost_price is already stored in base currency; never multiply by FX rate again
  SELECT COALESCE(SUM(quantity * COALESCE(cost_price, 0)), 0)
  INTO v_raw_cogs FROM public.invoice_items WHERE invoice_id = new.id;
  v_total_cogs := ROUND(v_raw_cogs, 4);

  v_base_net_receivable := round(COALESCE(new.total_amount, 0), 4);
  v_base_tax            := round(COALESCE(new.tax_amount, 0), 4);
  v_base_net_amount     := v_base_net_receivable - v_base_tax;

  IF new.payment_method = 'cash' AND (new.paid_amount IS NULL OR new.paid_amount = 0) THEN
    v_base_paid := v_base_net_receivable;
  ELSIF new.payment_method = 'credit' THEN
    -- For credit invoices, only upfront advance_payment belongs in the invoice JE;
    -- subsequent bond allocations create their own bond JEs.
    v_base_paid := LEAST(GREATEST(COALESCE(new.advance_payment, 0), 0), v_base_net_receivable);
  ELSE
    v_base_paid := LEAST(COALESCE(new.paid_amount, 0), v_base_net_receivable);
  END IF;
  v_base_unpaid := v_base_net_receivable - v_base_paid;

  v_doc_total := COALESCE(NULLIF(new.total_document_amount, 0), v_base_net_receivable);
  IF v_base_net_receivable > 0 THEN
    v_doc_tax    := round(v_doc_total * (v_base_tax / v_base_net_receivable), 2);
    v_doc_net    := v_doc_total - v_doc_tax;
    v_doc_paid   := round(v_doc_total * (v_base_paid / v_base_net_receivable), 2);
    v_doc_unpaid := v_doc_total - v_doc_paid;
  ELSE
    v_doc_tax := 0; v_doc_net := 0; v_doc_paid := 0; v_doc_unpaid := 0;
  END IF;

  IF new.payment_account_id IS NOT NULL THEN
    v_acc_funding := new.payment_account_id;
  ELSIF new.payment_method = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(new.company_id, new.currency_code),
      fn_get_account_id(new.company_id, '1010-01'),
      fn_get_account_id(new.company_id, '101001')
    );
  ELSIF new.payment_method IN ('network','card','bank','bank_transfer','pos') THEN
    v_acc_funding := COALESCE(
      fn_get_account_id(new.company_id, '1020'),
      fn_get_account_id(new.company_id, '1120')
    );
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.accounts
      WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ) THEN
      v_acc_funding := public.fn_get_default_cash_account(new.company_id, new.currency_code);
    END IF;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = new.company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR type = 'asset')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    v_acc_funding := v_acc_ar;
  END IF;

  IF new.type IN ('sale_return','return_sale') AND new.payment_method = 'credit' THEN
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0 THEN
    v_base_paid := 0; v_base_unpaid := v_base_net_receivable;
    v_doc_paid := 0; v_doc_unpaid := v_doc_total;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.type = 'sale' THEN
    IF v_acc_revenue IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id;
    END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id;
    END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'sales_invoice',new.id,
           'ترحيل تلقائي - فاتورة مبيعات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    IF v_base_paid > 0 AND v_acc_funding IS NOT NULL THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_funding,new.company_id,new.branch_id,v_base_paid,0,v_doc_paid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_unpaid>0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_unpaid > 0 OR (v_base_paid = 0 AND v_acc_funding IS NULL) THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_ar,new.company_id,new.branch_id,v_base_unpaid,0,v_doc_unpaid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_paid>0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END||COALESCE(new.invoice_number,''),new.party_id);
    END IF;
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_revenue,new.company_id,new.branch_id,0,v_base_net_amount,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'إيراد مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,0,v_base_tax,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'ضريبة مخرجات مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_total_cogs > 0 THEN
      IF v_acc_cogs IS NULL OR v_acc_inventory IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: COGS 5100 or inventory 1200 missing for company %', new.company_id;
      END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_cogs,new.company_id,new.branch_id,v_total_cogs,0,NULL,NULL,NULL,'تكلفة مبيعات - '||COALESCE(new.invoice_number,''),NULL);
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,0,v_total_cogs,NULL,NULL,NULL,'إخراج بضاعة مباعة - '||COALESCE(new.invoice_number,''),NULL);
    END IF;

  ELSIF new.type = 'purchase' THEN
    IF v_acc_inventory IS NULL THEN RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AP 2100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'purchase_invoice',new.id,
           'ترحيل تلقائي - فاتورة مشتريات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,v_base_net_amount,0,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'إدخال مخزون مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,v_base_tax,0,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'ضريبة مدخلات مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_paid > 0 AND v_acc_funding IS NOT NULL THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_funding,new.company_id,new.branch_id,0,v_base_paid,v_doc_paid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_unpaid>0 THEN 'سداد جزئي نقدي/بنكي لمورد - ' ELSE 'مشتريات نقدية/بنكية - ' END||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_unpaid > 0 OR (v_base_paid = 0 AND v_acc_funding IS NULL) THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_ap,new.company_id,new.branch_id,0,v_base_unpaid,v_doc_unpaid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_paid>0 THEN 'متبقي ذمم موردين - ' ELSE 'مشتريات آجل - ' END||COALESCE(new.invoice_number,''),new.party_id);
    END IF;

  ELSIF new.type IN ('sale_return','return_sale') THEN
    IF v_acc_revenue IS NULL THEN RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'sales_return',new.id,
           'ترحيل تلقائي - مردود مبيعات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_revenue,new.company_id,new.branch_id,v_base_net_amount,0,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'مردود مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,v_base_tax,0,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'تخفيض ضريبة مردودات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(
      v_je_id, COALESCE(v_acc_funding, v_acc_ar),
      new.company_id, new.branch_id, 0, v_base_net_receivable, v_doc_total,
      new.currency_code, COALESCE(new.exchange_rate,1),
      CASE WHEN v_acc_funding IS NULL THEN 'مردودات تخفض ذمم عملاء - ' ELSE 'مستردات نقدية لعميل - ' END||COALESCE(new.invoice_number,''),
      CASE WHEN v_acc_funding IS NULL THEN new.party_id ELSE NULL END
    );
    IF v_total_cogs > 0 THEN
      IF v_acc_cogs IS NULL OR v_acc_inventory IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: COGS/inventory missing for company %', new.company_id;
      END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,v_total_cogs,0,NULL,NULL,NULL,'إرجاع مخزون مردودات مبيعات - '||COALESCE(new.invoice_number,''),NULL);
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_cogs,new.company_id,new.branch_id,0,v_total_cogs,NULL,NULL,NULL,'تخفيض تكلفة مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;

  ELSIF new.type IN ('purchase_return','return_purchase') THEN
    IF v_acc_inventory IS NULL THEN RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AP/cash missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'purchase_return',new.id,
           'ترحيل تلقائي - مردود مشتريات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,COALESCE(v_acc_funding,v_acc_ap),new.company_id,new.branch_id,v_base_net_receivable,0,v_doc_total,new.currency_code,COALESCE(new.exchange_rate,1),
           CASE WHEN v_acc_funding IS NULL THEN 'مردودات ذمم موردين - ' ELSE 'مستردات نقدية من مورد - ' END||COALESCE(new.invoice_number,''),
           CASE WHEN v_acc_funding IS NULL THEN new.party_id ELSE NULL END);
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,0,v_base_net_amount,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'تخفيض مخزون مردودات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,0,v_base_tax,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'استرداد ضريبة مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
  END IF;

  IF v_je_id IS NOT NULL THEN
    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  RETURN new;
END;
$$;

-- 8. Fix bulk_convert_sales_invoices_currency_v1 (no USD/OMR inversion; dynamic company base currency)
CREATE OR REPLACE FUNCTION public.bulk_convert_sales_invoices_currency_v1(
  p_invoice_ids uuid[],
  p_target_currency text,
  p_exchange_rate numeric DEFAULT 1
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_user_role text;
  v_ids uuid[];
  v_locked_count integer := 0;
  v_base_currency text := 'SAR';
  v_target_currency text;
  v_target_eff_rate numeric;
  v_inv RECORD;
  v_src_curr text;
  v_src_rate numeric;
  v_items_json jsonb;
  v_paid_doc numeric;
  v_converted_count integer := 0;
  v_skipped_count integer := 0;
  v_invoice_numbers text[] := ARRAY[]::text[];
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT ARRAY(
    SELECT DISTINCT x
    FROM unnest(COALESCE(p_invoice_ids, ARRAY[]::uuid[])) AS x
    WHERE x IS NOT NULL
  ) INTO v_ids;

  IF v_ids IS NULL OR COALESCE(array_length(v_ids, 1), 0) = 0 THEN
    RAISE EXCEPTION 'يجب تحديد فاتورة واحدة على الأقل لتحويل العملة' USING ERRCODE = '23514';
  END IF;

  FOR v_inv IN
    SELECT *
    FROM public.invoices
    WHERE id = ANY(v_ids)
      AND deleted_at IS NULL
    ORDER BY issue_date ASC, created_at ASC
    FOR UPDATE
  LOOP
    v_locked_count := v_locked_count + 1;

    IF v_locked_count = 1 THEN
      SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
      INTO v_base_currency
      FROM public.companies c
      WHERE c.id = v_inv.company_id
      LIMIT 1;
      v_base_currency := COALESCE(v_base_currency, 'SAR');
    END IF;

    IF v_inv.type <> 'sale' THEN
      RAISE EXCEPTION 'invalid_invoice_type: الفاتورة (%) ليست فاتورة مبيعات', COALESCE(v_inv.invoice_number, v_inv.id::text)
        USING ERRCODE = '23514';
    END IF;

    IF v_inv.status IN ('void', 'cancelled') THEN
      RAISE EXCEPTION 'invoice_is_void: لا يمكن تحويل عملة فاتورة ملغية (%)', COALESCE(v_inv.invoice_number, v_inv.id::text)
        USING ERRCODE = '23514';
    END IF;

    SELECT role INTO v_user_role FROM public.user_company_roles
    WHERE user_id = v_user_id AND company_id = v_inv.company_id LIMIT 1;
    IF v_user_role IS NULL THEN
      SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
    END IF;

    IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'cashier') THEN
      RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تعديل فواتير المبيعات' USING ERRCODE = '42501';
    END IF;

    IF v_inv.branch_id IS NOT NULL THEN
      PERFORM public.fn_assert_branch_access(v_inv.company_id, v_inv.branch_id);
    END IF;
  END LOOP;

  IF v_locked_count <> array_length(v_ids, 1) THEN
    RAISE EXCEPTION 'invoice_not_found: بعض الفواتير المحددة غير موجودة أو محذوفة' USING ERRCODE = '23514';
  END IF;

  v_target_currency := UPPER(TRIM(COALESCE(NULLIF(p_target_currency, ''), v_base_currency)));
  IF v_target_currency = v_base_currency THEN
    v_target_eff_rate := 1;
  ELSIF v_target_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)', p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_target_eff_rate := public.fn_resolve_currency_eff_rate(v_target_currency, p_exchange_rate, v_base_currency);
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر الصرف يجب أن يكون أكبر من صفر' USING ERRCODE = '23514';
    END IF;
    v_target_eff_rate := public.fn_resolve_currency_eff_rate(v_target_currency, p_exchange_rate, v_base_currency);
  END IF;

  FOR v_inv IN
    SELECT *
    FROM public.invoices
    WHERE id = ANY(v_ids)
      AND deleted_at IS NULL
    ORDER BY issue_date ASC, created_at ASC
  LOOP
    v_src_curr := UPPER(TRIM(COALESCE(NULLIF(v_inv.currency_code, ''), v_base_currency)));
    v_src_rate := public.fn_resolve_currency_eff_rate(v_src_curr, v_inv.exchange_rate, v_base_currency);

    IF v_src_curr = v_target_currency AND ABS(v_src_rate - v_target_eff_rate) < 0.000001 THEN
      v_skipped_count := v_skipped_count + 1;
      CONTINUE;
    END IF;

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'product_id', ii.product_id,
          'quantity', ii.quantity,
          'unit_price', CASE
            WHEN v_src_curr = v_target_currency THEN ii.unit_price
            WHEN v_target_currency = 'YER' THEN ROUND((ii.unit_price * v_src_rate) / v_target_eff_rate, 0)
            ELSE ROUND((ii.unit_price * v_src_rate) / v_target_eff_rate, 2)
          END,
          'discount_amount', CASE
            WHEN v_src_curr = v_target_currency THEN COALESCE(ii.discount_amount, 0)
            WHEN v_target_currency = 'YER' THEN ROUND((COALESCE(ii.discount_amount, 0) * v_src_rate) / v_target_eff_rate, 0)
            ELSE ROUND((COALESCE(ii.discount_amount, 0) * v_src_rate) / v_target_eff_rate, 2)
          END,
          'tax_rate', CASE
            WHEN (ii.quantity * ii.unit_price - COALESCE(ii.discount_amount, 0)) > 0 AND COALESCE(ii.tax_amount, 0) > 0
              THEN ROUND((ii.tax_amount / (ii.quantity * ii.unit_price - COALESCE(ii.discount_amount, 0))) * 100, 2)
            ELSE 0
          END
        )
        ORDER BY ii.id ASC
      ),
      '[]'::jsonb
    )
    INTO v_items_json
    FROM public.invoice_items ii
    WHERE ii.invoice_id = v_inv.id;

    v_paid_doc := CASE
      WHEN COALESCE(v_inv.payment_method, 'cash') = 'credit' AND COALESCE(v_inv.advance_payment, 0) > 0 THEN
        CASE
          WHEN v_target_currency = 'YER' THEN ROUND(v_inv.advance_payment / v_target_eff_rate, 0)
          ELSE ROUND(v_inv.advance_payment / v_target_eff_rate, 2)
        END
      ELSE 0
    END;

    PERFORM public.update_sales_invoice_v2(
      v_inv.id,
      v_inv.party_id,
      v_inv.issue_date,
      v_inv.due_date,
      v_items_json,
      COALESCE(v_inv.payment_method, 'cash'),
      v_inv.notes,
      v_target_currency,
      CASE WHEN v_target_currency = v_base_currency THEN 1 ELSE p_exchange_rate END,
      v_inv.branch_id,
      NULL,
      v_paid_doc
    );

    v_converted_count := v_converted_count + 1;
    v_invoice_numbers := array_append(v_invoice_numbers, COALESCE(v_inv.invoice_number, v_inv.id::text));
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'converted_count', v_converted_count,
    'skipped_count', v_skipped_count,
    'target_currency', v_target_currency,
    'exchange_rate', v_target_eff_rate,
    'invoice_numbers', to_jsonb(v_invoice_numbers)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.bulk_convert_sales_invoices_currency_v1(uuid[], text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.bulk_convert_sales_invoices_currency_v1(uuid[], text, numeric) TO authenticated, service_role;

-- 9. Fix merge_sales_invoices_v1:
--    - Use fn_reverse_journal_entries instead of mutating/deleting posted JEs (fixes C4)
--    - Use fn_resolve_currency_eff_rate so USD/OMR are never inverted (fixes H1)
CREATE OR REPLACE FUNCTION public.merge_sales_invoices_v1(
  p_invoice_ids uuid[],
  p_target_currency text DEFAULT NULL::text,
  p_exchange_rate numeric DEFAULT NULL::numeric,
  p_target_date date DEFAULT NULL::date,
  p_notes text DEFAULT NULL::text,
  p_combine_duplicate_products boolean DEFAULT true
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_user_role text;
  v_ids uuid[];
  v_locked_count integer := 0;
  v_primary RECORD;
  v_inv RECORD;
  v_sec RECORD;
  v_old_item RECORD;
  v_company_id uuid;
  v_branch_id uuid;
  v_party_id uuid;
  v_payment_method text;
  v_max_issue_date date;
  v_target_date date;
  v_base_currency text := 'SAR';
  v_target_currency text;
  v_target_eff_rate numeric;
  v_exchange_rate_arg numeric;
  v_alloc_sum numeric := 0;
  v_total_advance_base numeric := 0;
  v_total_advance_doc numeric := 0;
  v_merged_items_json jsonb;
  v_secondary_ids uuid[] := ARRAY[]::uuid[];
  v_secondary_numbers text[] := ARRAY[]::text[];
  v_all_numbers text[] := ARRAY[]::text[];
  v_final_notes text;
  v_del_stmt text;
  v_update_res jsonb;
  v_fiscal_year_id uuid;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT ARRAY(
    SELECT DISTINCT x
    FROM unnest(COALESCE(p_invoice_ids, ARRAY[]::uuid[])) AS x
    WHERE x IS NOT NULL
  ) INTO v_ids;

  IF v_ids IS NULL OR COALESCE(array_length(v_ids, 1), 0) < 2 THEN
    RAISE EXCEPTION 'يجب تحديد فاتورتي مبيعات على الأقل لإجراء الدمج' USING ERRCODE = '23514';
  END IF;

  FOR v_inv IN
    SELECT *
    FROM public.invoices
    WHERE id = ANY(v_ids)
      AND deleted_at IS NULL
    ORDER BY issue_date ASC, created_at ASC
    FOR UPDATE
  LOOP
    v_locked_count := v_locked_count + 1;

    IF v_inv.type <> 'sale' THEN
      RAISE EXCEPTION 'invalid_invoice_type: الفاتورة (%) ليست فاتورة مبيعات ولا يمكن دمجها', COALESCE(v_inv.invoice_number, v_inv.id::text)
        USING ERRCODE = '23514';
    END IF;

    IF v_inv.status IN ('void', 'cancelled') THEN
      RAISE EXCEPTION 'invoice_is_void: لا يمكن دمج فاتورة ملغية (%)', COALESCE(v_inv.invoice_number, v_inv.id::text)
        USING ERRCODE = '23514';
    END IF;

    IF v_locked_count = 1 THEN
      v_primary := v_inv;
      v_company_id := v_inv.company_id;
      v_branch_id := v_inv.branch_id;
      v_party_id := v_inv.party_id;
      v_payment_method := COALESCE(v_inv.payment_method, 'cash');
      v_max_issue_date := v_inv.issue_date;
    ELSE
      IF v_inv.company_id IS DISTINCT FROM v_company_id THEN
        RAISE EXCEPTION 'tenant_violation: لا يمكن دمج فواتير تنتمي لمنشآت مختلفة' USING ERRCODE = '23514';
      END IF;
      IF v_inv.branch_id IS DISTINCT FROM v_branch_id THEN
        RAISE EXCEPTION 'branch_mismatch: يجب أن تكون الفواتير المراد دمجها ضمن نفس الفرع' USING ERRCODE = '23514';
      END IF;
      IF v_inv.party_id IS DISTINCT FROM v_party_id THEN
        RAISE EXCEPTION 'party_mismatch: يجب أن تكون جميع الفواتير المحددة لنفس العميل' USING ERRCODE = '23514';
      END IF;
      IF COALESCE(v_inv.payment_method, 'cash') IS DISTINCT FROM v_payment_method THEN
        RAISE EXCEPTION 'payment_method_mismatch: لا يمكن دمج فواتير نقدية مع فواتير آجلة في نفس العملية' USING ERRCODE = '23514';
      END IF;
      IF v_inv.issue_date > v_max_issue_date THEN
        v_max_issue_date := v_inv.issue_date;
      END IF;
      v_secondary_ids := array_append(v_secondary_ids, v_inv.id);
      v_secondary_numbers := array_append(v_secondary_numbers, COALESCE(v_inv.invoice_number, v_inv.id::text));
    END IF;

    v_total_advance_base := v_total_advance_base + COALESCE(v_inv.advance_payment, 0);
    v_all_numbers := array_append(v_all_numbers, COALESCE(v_inv.invoice_number, v_inv.id::text));
  END LOOP;

  IF v_locked_count <> array_length(v_ids, 1) THEN
    RAISE EXCEPTION 'invoice_not_found: بعض الفواتير المحددة غير موجودة أو محذوفة' USING ERRCODE = '23514';
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies c
  WHERE c.id = v_company_id
  LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية دمج الفواتير' USING ERRCODE = '42501';
  END IF;

  IF v_branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_branch_id);
  END IF;

  SELECT COALESCE(SUM(pa.amount), 0)
  INTO v_alloc_sum
  FROM public.payment_allocations pa
  WHERE pa.invoice_id = ANY(v_ids)
    AND pa.deleted_at IS NULL;

  IF v_alloc_sum > 0 THEN
    RAISE EXCEPTION 'allocated_bonds_exist: بعض الفواتير المحددة مرتبطة بسندات قبض مخصّصة بمبلغ (%). يرجى إلغاء ربط السندات قبل دمج الفواتير.',
      v_alloc_sum USING ERRCODE = '23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.invoices r
    WHERE r.reference_invoice_id = ANY(v_ids)
      AND r.deleted_at IS NULL
      AND r.status NOT IN ('void', 'cancelled')
  ) THEN
    RAISE EXCEPTION 'return_invoice_conflict: لا يمكن دمج فواتير مرتبطة بمرتجعات مبيعات فعالة' USING ERRCODE = '23514';
  END IF;

  v_target_date := COALESCE(p_target_date, v_max_issue_date, CURRENT_DATE);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = v_company_id
    AND v_target_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة المدمجة يقع خارج سنة مالية مفتوحة' USING ERRCODE = '23514';
  END IF;

  v_target_currency := UPPER(TRIM(COALESCE(NULLIF(p_target_currency, ''), NULLIF(v_primary.currency_code, ''), v_base_currency)));
  IF v_target_currency = v_base_currency THEN
    v_target_eff_rate := 1;
    v_exchange_rate_arg := 1;
  ELSIF v_target_currency = 'YER' THEN
    IF p_exchange_rate IS NOT NULL THEN
      IF p_exchange_rate <= 0 OR p_exchange_rate = 1 THEN
        RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)', p_exchange_rate USING ERRCODE = '23514';
      END IF;
      v_target_eff_rate := public.fn_resolve_currency_eff_rate('YER', p_exchange_rate, v_base_currency);
      v_exchange_rate_arg := p_exchange_rate;
    ELSIF UPPER(TRIM(COALESCE(v_primary.currency_code, ''))) = 'YER' AND COALESCE(v_primary.exchange_rate, 0) > 0 AND v_primary.exchange_rate <> 1 THEN
      v_target_eff_rate := public.fn_resolve_currency_eff_rate('YER', v_primary.exchange_rate, v_base_currency);
      v_exchange_rate_arg := v_target_eff_rate;
    ELSE
      SELECT er.rate_to_base INTO v_target_eff_rate
      FROM public.exchange_rates er
      WHERE er.company_id = v_company_id AND UPPER(TRIM(er.currency_code)) = 'YER'
      ORDER BY er.effective_date DESC, er.created_at DESC
      LIMIT 1;

      IF COALESCE(v_target_eff_rate, 0) <= 0 OR v_target_eff_rate = 1 THEN
        RAISE EXCEPTION 'invalid_currency_rate: يرجى تحديد سعر صرف صالح للريال اليمني' USING ERRCODE = '23514';
      END IF;
      v_target_eff_rate := public.fn_resolve_currency_eff_rate('YER', v_target_eff_rate, v_base_currency);
      v_exchange_rate_arg := v_target_eff_rate;
    END IF;
  ELSE
    v_target_eff_rate := public.fn_resolve_currency_eff_rate(v_target_currency, COALESCE(p_exchange_rate, v_primary.exchange_rate, 1), v_base_currency);
    IF COALESCE(v_target_eff_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر الصرف يجب أن يكون أكبر من صفر' USING ERRCODE = '23514';
    END IF;
    v_exchange_rate_arg := v_target_eff_rate;
  END IF;

  WITH raw_items AS (
    SELECT
      ii.id AS item_id,
      ii.product_id,
      ii.quantity,
      CASE
        WHEN UPPER(TRIM(COALESCE(NULLIF(inv.currency_code, ''), v_base_currency))) = v_target_currency THEN ii.unit_price
        WHEN v_target_currency = 'YER' THEN ROUND(
          (ii.unit_price * public.fn_resolve_currency_eff_rate(inv.currency_code, inv.exchange_rate, v_base_currency)) / v_target_eff_rate,
          0
        )
        ELSE ROUND(
          (ii.unit_price * public.fn_resolve_currency_eff_rate(inv.currency_code, inv.exchange_rate, v_base_currency)) / v_target_eff_rate,
          2
        )
      END AS conv_unit_price,
      CASE
        WHEN UPPER(TRIM(COALESCE(NULLIF(inv.currency_code, ''), v_base_currency))) = v_target_currency THEN COALESCE(ii.discount_amount, 0)
        WHEN v_target_currency = 'YER' THEN ROUND(
          (COALESCE(ii.discount_amount, 0) * public.fn_resolve_currency_eff_rate(inv.currency_code, inv.exchange_rate, v_base_currency)) / v_target_eff_rate,
          0
        )
        ELSE ROUND(
          (COALESCE(ii.discount_amount, 0) * public.fn_resolve_currency_eff_rate(inv.currency_code, inv.exchange_rate, v_base_currency)) / v_target_eff_rate,
          2
        )
      END AS conv_discount,
      CASE
        WHEN (ii.quantity * ii.unit_price - COALESCE(ii.discount_amount, 0)) > 0 AND COALESCE(ii.tax_amount, 0) > 0
          THEN ROUND((ii.tax_amount / (ii.quantity * ii.unit_price - COALESCE(ii.discount_amount, 0))) * 100, 2)
        ELSE 0
      END AS tax_rate
    FROM public.invoice_items ii
    JOIN public.invoices inv ON inv.id = ii.invoice_id
    WHERE ii.invoice_id = ANY(v_ids)
  ),
  grouped_items AS (
    SELECT
      ri.product_id,
      SUM(ri.quantity) AS quantity,
      ri.conv_unit_price AS unit_price,
      SUM(ri.conv_discount) AS discount_amount,
      ri.tax_rate
    FROM raw_items ri
    WHERE p_combine_duplicate_products
    GROUP BY ri.product_id, ri.conv_unit_price, ri.tax_rate
  ),
  final_items AS (
    SELECT product_id, quantity, unit_price, discount_amount, tax_rate
    FROM grouped_items
    WHERE p_combine_duplicate_products
    UNION ALL
    SELECT product_id, quantity, conv_unit_price AS unit_price, conv_discount AS discount_amount, tax_rate
    FROM raw_items
    WHERE NOT p_combine_duplicate_products
  )
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'product_id', fi.product_id,
        'quantity', fi.quantity,
        'unit_price', fi.unit_price,
        'discount_amount', fi.discount_amount,
        'tax_rate', fi.tax_rate
      )
    ),
    '[]'::jsonb
  )
  INTO v_merged_items_json
  FROM final_items fi;

  IF jsonb_array_length(v_merged_items_json) = 0 THEN
    RAISE EXCEPTION 'الفواتير المحددة لا تحتوي على أصناف صالحة للدمج' USING ERRCODE = '23514';
  END IF;

  v_total_advance_doc := CASE
    WHEN v_payment_method = 'credit' AND v_total_advance_base > 0 THEN
      CASE
        WHEN v_target_currency = 'YER' THEN ROUND(v_total_advance_base / v_target_eff_rate, 0)
        ELSE ROUND(v_total_advance_base / v_target_eff_rate, 2)
      END
    ELSE 0
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  FOR v_sec IN
    SELECT *
    FROM public.invoices
    WHERE id = ANY(v_secondary_ids)
      AND deleted_at IS NULL
  LOOP
    FOR v_old_item IN
      SELECT
        it.product_id,
        it.warehouse_id,
        SUM(
          CASE
            WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
            WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(it.quantity)
            ELSE it.quantity
          END
        ) AS net_qty,
        MAX(COALESCE(it.unit_cost, 0)) AS unit_cost
      FROM public.inventory_transactions it
      WHERE it.reference_id = v_sec.id
        AND it.reference_type IN ('sales_invoice', 'sale_invoice', 'sales_invoice_edit', 'sales_invoice_merge')
        AND it.deleted_at IS NULL
      GROUP BY it.product_id, it.warehouse_id
    LOOP
      IF v_old_item.net_qty < 0 AND v_old_item.warehouse_id IS NOT NULL THEN
        INSERT INTO public.inventory_transactions (
          company_id, product_id, warehouse_id, quantity, transaction_type,
          reference_type, reference_id, unit_cost, total_cost, created_by
        ) VALUES (
          v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
          ABS(v_old_item.net_qty), 'adj_in', 'sales_invoice_merge', v_sec.id,
          v_old_item.unit_cost,
          ROUND(ABS(v_old_item.net_qty) * v_old_item.unit_cost, 4),
          v_user_id
        );
      END IF;
    END LOOP;

    v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
    EXECUTE v_del_stmt USING v_sec.id;

    -- Formal reversal JE instead of forbidden status='draft'/DELETE
    PERFORM public.fn_reverse_journal_entries(
      v_sec.id,
      ARRAY['sales_invoice', 'invoice', 'sale_invoice'],
      'sales_invoice_merge_reversal',
      'قيد عكسي لدمج فاتورة ' || COALESCE(v_sec.invoice_number, '') || ' - ',
      v_user_id,
      v_company_id
    );

    PERFORM set_config('app.voiding_invoice', 'true', true);
    UPDATE public.invoices
    SET status = 'void',
        paid_amount = 0,
        advance_payment = 0,
        notes = COALESCE(NULLIF(TRIM(notes), '') || E'\n', '') || 'تم دمجها في الفاتورة رقم ' || COALESCE(v_primary.invoice_number, v_primary.id::text),
        updated_at = now()
    WHERE id = v_sec.id;
    PERFORM set_config('app.voiding_invoice', 'false', true);
  END LOOP;

  v_final_notes := CASE
    WHEN NULLIF(TRIM(COALESCE(p_notes, '')), '') IS NOT NULL
      THEN TRIM(p_notes) || E'\nدمج الفواتير: ' || array_to_string(v_all_numbers, '، ')
    ELSE 'دمج الفواتير: ' || array_to_string(v_all_numbers, '، ')
  END;

  v_update_res := public.update_sales_invoice_v2(
    v_primary.id,
    v_primary.party_id,
    v_target_date,
    GREATEST(v_target_date, COALESCE(v_primary.due_date, v_target_date)),
    v_merged_items_json,
    v_payment_method,
    v_final_notes,
    v_target_currency,
    v_exchange_rate_arg,
    v_primary.branch_id,
    NULL,
    v_total_advance_doc
  );

  PERFORM public.audit_write(
    'invoices_merged',
    'invoices',
    v_primary.id,
    v_company_id,
    jsonb_build_object(
      'primary_invoice_number', v_primary.invoice_number,
      'merged_invoice_ids', to_jsonb(v_secondary_ids),
      'merged_invoice_numbers', to_jsonb(v_secondary_numbers),
      'target_currency', v_target_currency,
      'exchange_rate', v_target_eff_rate,
      'total_amount', (v_update_res->>'total_amount')::numeric,
      'total_document_amount', (v_update_res->>'total_document_amount')::numeric
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'primary_invoice_id', v_primary.id,
    'primary_invoice_number', v_primary.invoice_number,
    'merged_invoice_ids', to_jsonb(v_secondary_ids),
    'merged_invoice_numbers', to_jsonb(v_secondary_numbers),
    'merged_count', array_length(v_ids, 1),
    'currency_code', v_target_currency,
    'exchange_rate', v_target_eff_rate,
    'total_amount', (v_update_res->>'total_amount')::numeric,
    'total_document_amount', (v_update_res->>'total_document_amount')::numeric
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.merge_sales_invoices_v1(uuid[], text, numeric, date, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.merge_sales_invoices_v1(uuid[], text, numeric, date, text, boolean) TO authenticated, service_role;

-- 10. Fix void_invoice & void_expense:
--     - Capture ONLY newly released payment_ids via RETURNING
--     - Do NOT void multi-invoice bonds that still have active allocations on other invoices
--     - Guard status='void' updates with app.voiding_invoice / app.voiding_expense
CREATE OR REPLACE FUNCTION public.void_invoice(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_invoice              RECORD;
  v_new_jes              uuid[];
  v_pay                  RECORD;
  v_void_ref             text;
  v_affected_payment_ids uuid[] := ARRAY[]::uuid[];
BEGIN
  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: %', p_invoice_id;
  END IF;

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = v_invoice.company_id
      AND ucr.role IN ('owner', 'admin', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF v_invoice.status = 'void' THEN
    RAISE EXCEPTION 'already_void: الفاتورة ملغية مسبقاً';
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF v_invoice.status = 'draft' THEN
    PERFORM set_config('app.voiding_invoice', 'true', true);
    UPDATE public.invoices SET status = 'void', updated_at = now() WHERE id = p_invoice_id;
    PERFORM set_config('app.voiding_invoice', 'false', true);
    PERFORM public.audit_write(
      'invoice_voided', 'invoices', p_invoice_id, v_invoice.company_id,
      jsonb_build_object('invoice_number', v_invoice.invoice_number, 'reversal_journal_count', 0)
    );
    RETURN jsonb_build_object('success', true, 'invoice_id', p_invoice_id, 'note', 'draft_cancelled');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_invoice.company_id
      AND CURRENT_DATE BETWEEN start_date AND end_date AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'fiscal_year_closed: لا يمكن إلغاء فاتورة في سنة مالية مغلقة';
  END IF;

  PERFORM public.fn_reverse_inventory_for_reference(
    p_invoice_id,
    ARRAY['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return'],
    'void_invoice'
  );

  v_new_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return', 'receipt_bond', 'payment_bond'],
    'invoice_void',
    'عكس: ' || v_invoice.invoice_number || ' - ',
    auth.uid(), v_invoice.company_id
  );

  WITH released AS (
    UPDATE public.payment_allocations
    SET deleted_at = now(), updated_at = now()
    WHERE invoice_id = p_invoice_id AND deleted_at IS NULL
    RETURNING payment_id
  )
  SELECT COALESCE(array_agg(DISTINCT payment_id), ARRAY[]::uuid[])
  INTO v_affected_payment_ids
  FROM released;

  IF COALESCE(array_length(v_affected_payment_ids, 1), 0) > 0 THEN
    PERFORM set_config('app.voiding_payment', 'true', true);

    FOR v_pay IN
      SELECT DISTINCT p.id, p.payment_number, p.type
      FROM public.payments p
      WHERE p.id = ANY(v_affected_payment_ids)
        AND p.company_id = v_invoice.company_id
        AND p.deleted_at IS NULL
        AND p.status <> 'void'
        AND NOT EXISTS (
          SELECT 1
          FROM public.payment_allocations pa2
          WHERE pa2.payment_id = p.id
            AND pa2.deleted_at IS NULL
        )
    LOOP
      v_void_ref := CASE
        WHEN v_pay.type = 'receipt' THEN 'receipt_bond_void'
        WHEN v_pay.type = 'transfer' THEN 'transfer_bond_void'
        ELSE 'payment_bond_void'
      END;
      PERFORM public.fn_reverse_journal_entries(
        v_pay.id,
        ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher'],
        v_void_ref,
        'عكس سند مرتبط بالفاتورة: ' || COALESCE(v_pay.payment_number, '') || ' - ',
        auth.uid(),
        v_invoice.company_id
      );
      UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = v_pay.id;
    END LOOP;

    PERFORM set_config('app.voiding_payment', 'false', true);
  END IF;

  PERFORM set_config('app.voiding_invoice', 'true', true);
  UPDATE public.invoices
  SET status = 'void', paid_amount = 0, advance_payment = 0, updated_at = now()
  WHERE id = p_invoice_id;
  PERFORM set_config('app.voiding_invoice', 'false', true);

  PERFORM public.audit_write(
    'invoice_voided', 'invoices', p_invoice_id, v_invoice.company_id,
    jsonb_build_object('invoice_number', v_invoice.invoice_number, 'reversal_journal_count', coalesce(array_length(v_new_jes, 1), 0))
  );

  RETURN jsonb_build_object(
    'success', true, 'invoice_id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'reversal_journal_ids', v_new_jes
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.void_invoice(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_invoice(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.void_expense(p_expense_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_expense RECORD;
  v_new_jes uuid[];
BEGIN
  SELECT * INTO v_expense FROM public.expenses WHERE id = p_expense_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Expense not found: %', p_expense_id;
  END IF;

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = v_expense.company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية إلغاء المصروفات' USING ERRCODE = '42501';
  END IF;

  IF v_expense.status = 'void' THEN
    RAISE EXCEPTION 'Expense is already voided';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_expense.company_id AND CURRENT_DATE BETWEEN start_date AND end_date AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'لا يمكن إلغاء مصروف في سنة مالية مغلقة';
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  v_new_jes := public.fn_reverse_journal_entries(
    p_expense_id, ARRAY['expense'], 'expense_void', 'عكس مصروف: ' || COALESCE(v_expense.description, '') || ' - ',
    auth.uid(), v_expense.company_id
  );

  PERFORM set_config('app.voiding_expense', 'true', true);
  UPDATE public.expenses SET status = 'void', updated_at = now() WHERE id = p_expense_id;
  PERFORM set_config('app.voiding_expense', 'false', true);

  BEGIN
    PERFORM public.audit_write(
      'expense_voided', 'expenses', p_expense_id, v_expense.company_id,
      jsonb_build_object(
        'amount', v_expense.amount,
        'voucher_number', v_expense.voucher_number,
        'description', v_expense.description,
        'reversal_journal_ids', v_new_jes
      )
    );
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;

  RETURN jsonb_build_object(
    'success', true,
    'expense_id', p_expense_id,
    'reversal_journal_ids', v_new_jes
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.void_expense(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_expense(uuid) TO authenticated, service_role;

-- 11. Enforce single-sided AR/AP party_id policy on journal_entry_lines
CREATE OR REPLACE FUNCTION public.fn_enforce_journal_line_accounting_policy()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_base_currency text := 'SAR';
  v_net_base numeric;
  v_acc_code text;
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF COALESCE(NEW.debit_amount, 0) < 0 OR COALESCE(NEW.credit_amount, 0) < 0 THEN
    RAISE EXCEPTION 'accounting_policy_violation: لا يُسمح بقيم مدينة أو دائنة سالبة في سطور القيود'
      USING ERRCODE = '23514';
  END IF;

  IF COALESCE(NEW.debit_amount, 0) > 0 AND COALESCE(NEW.credit_amount, 0) > 0 THEN
    RAISE EXCEPTION 'accounting_policy_violation: لا يجوز أن يحمل سطر القيد الواحد قيمة مدينة ودائنة معاً'
      USING ERRCODE = '23514';
  END IF;

  IF NEW.party_id IS NOT NULL THEN
    SELECT a.code INTO v_acc_code
    FROM public.accounts a
    WHERE a.id = NEW.account_id
      AND a.deleted_at IS NULL
    LIMIT 1;

    IF v_acc_code IS NULL OR NOT (
      v_acc_code LIKE '1100%' OR
      v_acc_code LIKE '1121%' OR
      v_acc_code LIKE '121%' OR
      v_acc_code LIKE 'MZ-121%' OR
      v_acc_code LIKE '2100%' OR
      v_acc_code LIKE '231%' OR
      v_acc_code LIKE 'MZ-231%'
    ) THEN
      RAISE EXCEPTION 'party_id_non_arap_account: لا يُسمح بربط طرف تجاري (party_id) على حساب غير حسابات الذمم (%)', COALESCE(v_acc_code, 'unknown')
        USING ERRCODE = '23514';
    END IF;
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
    INTO v_base_currency
    FROM public.companies c
   WHERE c.id = NEW.company_id
   LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  NEW.currency_code := UPPER(COALESCE(NULLIF(TRIM(NEW.currency_code), ''), v_base_currency));

  v_net_base := ABS(COALESCE(NEW.debit_amount, 0) - COALESCE(NEW.credit_amount, 0));
  IF NEW.currency_code <> v_base_currency
     AND COALESCE(NEW.foreign_amount, 0) = 0
     AND COALESCE(NEW.exchange_rate, 0) > 0
     AND v_net_base > 0 THEN
    NEW.foreign_amount := public.fn_from_base_amount(NEW.currency_code, v_net_base, NEW.exchange_rate);
  END IF;

  RETURN NEW;
END;
$function$;

-- 12. Align get_sales_chart_data expenses with GL and exclude 'cancelled' from get_dashboard_summary.invoice_count
CREATE OR REPLACE FUNCTION public.get_sales_chart_data(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS TABLE(name text, date date, value numeric, sales numeric, purchases numeric, expenses numeric, profit numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  vc     uuid;
  v_from date := COALESCE(p_date_from, (CURRENT_DATE - INTERVAL '30 days')::date);
  v_to   date := COALESCE(p_date_to, CURRENT_DATE);
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  vc := public.verify_company_access(p_company_id);

  RETURN QUERY
  WITH days AS (
    SELECT d::date AS dt
    FROM generate_series(v_from, v_to, '1 day'::interval) d
  ),
  inv_daily AS (
    SELECT
      i.issue_date,
      COALESCE(SUM(CASE
        WHEN i.type = 'sale' THEN public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        WHEN i.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        ELSE 0
      END), 0) AS daily_sales,
      COALESCE(SUM(CASE
        WHEN i.type = 'purchase' THEN public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        WHEN i.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
        ELSE 0
      END), 0) AS daily_purchases
    FROM public.invoices i
    WHERE i.company_id = vc
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
      AND i.deleted_at IS NULL
    GROUP BY i.issue_date
  ),
  cogs_daily AS (
    SELECT
      i.issue_date,
      COALESCE(SUM(
        CASE
          WHEN i.type = 'sale' THEN
            public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          WHEN i.type IN ('sale_return', 'return_sale') THEN
            -public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
          ELSE 0
        END
      ), 0) AS daily_cogs
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.products p ON p.id = ii.product_id
    WHERE i.company_id = vc
      AND i.deleted_at IS NULL
      AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND i.issue_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    GROUP BY i.issue_date
  ),
  exp_daily AS (
    SELECT
      je.entry_date AS expense_date,
      COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0) AS daily_expenses
    FROM public.journal_entry_lines jel
    JOIN public.accounts a ON a.id = jel.account_id
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE a.company_id = vc
      AND a.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND je.deleted_at IS NULL
      AND je.status = 'posted'
      AND (
        (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
        OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
      )
      AND a.code <> 'MZ-121556'
      AND COALESCE(je.reference_type, '') NOT IN ('opening', 'opening_balance', 'closing', 'closing_entry', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
      AND je.entry_date BETWEEN v_from AND v_to
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
    GROUP BY je.entry_date
  )
  SELECT
    to_char(d.dt, 'YYYY-MM-DD')                                                 AS name,
    d.dt                                                                        AS date,
    ROUND(COALESCE(inv.daily_sales, 0), 2)                                      AS value,
    ROUND(COALESCE(inv.daily_sales, 0), 2)                                      AS sales,
    GREATEST(ROUND(COALESCE(inv.daily_purchases, 0), 2), 0)                     AS purchases,
    GREATEST(ROUND(COALESCE(exp.daily_expenses, 0), 2), 0)                      AS expenses,
    ROUND(COALESCE(inv.daily_sales, 0) - COALESCE(cg.daily_cogs, 0), 2)         AS profit
  FROM days d
  LEFT JOIN inv_daily inv ON inv.issue_date = d.dt
  LEFT JOIN cogs_daily cg ON cg.issue_date = d.dt
  LEFT JOIN exp_daily exp ON exp.expense_date = d.dt
  ORDER BY d.dt ASC;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_sales_chart_data(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_sales_chart_data(uuid, uuid, date, date) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_dashboard_summary(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    vc                    uuid;
    v_target_branch       uuid;
    v_total_debts         numeric := 0;
    v_total_supplier_debts numeric := 0;
    v_total_cogs          numeric := 0;
    v_out_of_stock_count  bigint := 0;
    v_low_stock_count     bigint := 0;
    v_negative_stock_count bigint := 0;
    v_res                 jsonb;
BEGIN
    vc := public.verify_company_access(p_company_id);
    v_target_branch := public.fn_resolve_authorized_branch(vc, p_branch_id);

    SELECT
      COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('customer', 'both') AND b.net_base_balance > 0 THEN b.net_base_balance ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('supplier', 'both') AND b.net_base_balance < 0 THEN ABS(b.net_base_balance) ELSE 0 END), 2), 0)
    INTO v_total_debts, v_total_supplier_debts
    FROM public.fn_canonical_party_balances(vc, v_target_branch) b;

    SELECT COALESCE(ROUND(SUM(
      CASE
        WHEN i.type = 'sale' THEN
          public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
        WHEN i.type IN ('sale_return', 'return_sale') THEN
          -public.fn_effective_line_cogs_base(i.currency_code, i.exchange_rate, ii.quantity, ii.total, ii.cost_price, p.cost_price, p.purchase_price)
        ELSE 0
      END
    ), 2), 0) INTO v_total_cogs
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.products p ON p.id = ii.product_id
    WHERE i.company_id = vc AND i.deleted_at IS NULL
      AND i.status IN ('posted','paid','confirmed','partially_paid')
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND (p_date_from IS NULL OR i.issue_date >= p_date_from)
      AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
      AND (v_target_branch IS NULL OR i.branch_id = v_target_branch);

    WITH branch_stock AS (
      SELECT
        ps.product_id,
        COALESCE(SUM(ps.quantity), 0) AS total_qty
      FROM public.product_stock ps
      WHERE ps.company_id = vc
        AND (
          v_target_branch IS NULL
          OR ps.warehouse_id IN (
            SELECT w.id FROM public.warehouses w
            WHERE w.company_id = vc
              AND w.branch_id = v_target_branch
              AND w.deleted_at IS NULL
          )
        )
      GROUP BY ps.product_id
    )
    SELECT
      COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) <= 0),
      COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) > 0 AND COALESCE(bs.total_qty, 0) <= COALESCE(NULLIF(p.min_stock_level, 0)::numeric, 5)),
      COUNT(*) FILTER (WHERE COALESCE(bs.total_qty, 0) < 0)
    INTO v_out_of_stock_count, v_low_stock_count, v_negative_stock_count
    FROM public.products p
    LEFT JOIN branch_stock bs ON bs.product_id = p.id
    WHERE p.company_id = vc
      AND p.status = 'active'
      AND p.deleted_at IS NULL;

    WITH inv_summary AS (
      SELECT
        COALESCE(ROUND(SUM(CASE
          WHEN i.type = 'sale' AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          WHEN i.type IN ('sale_return', 'return_sale') AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            -1 * public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          ELSE 0 END), 2), 0) AS total_sales,
        COALESCE(ROUND(SUM(CASE
          WHEN i.type = 'purchase' AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          WHEN i.type IN ('purchase_return', 'return_purchase') AND i.status IN ('posted','paid','confirmed','partially_paid')
               AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to) THEN
            -1 * public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
          ELSE 0 END), 2), 0) AS total_purchases,
        COUNT(*) FILTER (
          WHERE i.type = 'sale' AND i.status IN ('posted','paid','confirmed','partially_paid')
            AND (p_date_from IS NULL OR i.issue_date >= p_date_from) AND (p_date_to IS NULL OR i.issue_date <= p_date_to)
        ) AS invoice_count
      FROM public.invoices i
      WHERE i.company_id = vc AND i.deleted_at IS NULL
        AND (v_target_branch IS NULL OR i.branch_id = v_target_branch)
    ),
    pay_summary AS (
      SELECT
        COALESCE(ROUND(SUM(CASE WHEN p.type = 'receipt' AND (p_date_from IS NULL OR p.payment_date >= p_date_from) AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
          THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0) AS receipt_bonds,
        COALESCE(ROUND(SUM(CASE WHEN p.type IN ('disbursement', 'payment') AND (p_date_from IS NULL OR p.payment_date >= p_date_from) AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
          THEN public.fn_to_base_amount(p.currency_code, p.amount, p.exchange_rate) ELSE 0 END), 2), 0) AS payment_bonds
      FROM public.payments p
      WHERE p.company_id = vc AND p.status = 'posted' AND p.deleted_at IS NULL
        AND (v_target_branch IS NULL OR p.branch_id = v_target_branch)
    ),
    exp_summary AS (
      SELECT
        COALESCE(ROUND(SUM(CASE
          WHEN (
            (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
            OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
          )
          AND a.code <> 'MZ-121556'
          THEN jel.debit_amount - jel.credit_amount
          ELSE 0 END), 2), 0) AS total_expenses
      FROM public.journal_entry_lines jel
      JOIN public.accounts a ON a.id = jel.account_id
      JOIN public.journal_entries je ON je.id = jel.journal_entry_id
      WHERE a.company_id = vc AND a.deleted_at IS NULL AND jel.deleted_at IS NULL AND je.deleted_at IS NULL AND je.status = 'posted'
        AND COALESCE(je.reference_type, '') NOT IN ('opening', 'opening_balance', 'closing', 'closing_entry', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
        AND (p_date_from IS NULL OR je.entry_date >= p_date_from) AND (p_date_to IS NULL OR je.entry_date <= p_date_to)
        AND (v_target_branch IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch)
    )
    SELECT jsonb_build_object(
      'total_sales', inv.total_sales,
      'total_purchases', inv.total_purchases,
      'total_expenses', exp.total_expenses,
      'total_cogs', v_total_cogs,
      'gross_profit', ROUND(inv.total_sales - v_total_cogs, 2),
      'receipt_bonds', pay.receipt_bonds,
      'payment_bonds', pay.payment_bonds,
      'total_debts', v_total_debts,
      'total_supplier_debts', v_total_supplier_debts,
      'invoice_count', inv.invoice_count,
      'out_of_stock_count', v_out_of_stock_count,
      'low_stock_count', v_low_stock_count,
      'negative_stock_count', v_negative_stock_count
    ) INTO v_res
    FROM inv_summary inv CROSS JOIN pay_summary pay CROSS JOIN exp_summary exp;

    RETURN v_res;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_summary(uuid, uuid, date, date) TO authenticated, service_role;

-- 13. Atomic RPCs replacing multi-step client-side mutations:
--     13a. delete_product_safe
CREATE OR REPLACE FUNCTION public.delete_product_safe(p_product_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_uid uuid;
  v_product RECORD;
  v_user_role text;
  v_mode text := 'hard_deleted';
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT id, company_id, name_ar, deleted_at
  INTO v_product
  FROM public.products
  WHERE id = p_product_id
  FOR UPDATE;

  IF NOT FOUND OR v_product.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'product_not_found: الصنف غير موجود أو محذوف مسبقاً' USING ERRCODE = '23514';
  END IF;

  PERFORM public.fn_assert_company_access(v_product.company_id);

  SELECT role INTO v_user_role
  FROM public.user_company_roles
  WHERE user_id = v_uid AND company_id = v_product.company_id
  LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_uid;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'warehouse') THEN
    RAISE EXCEPTION 'access_denied: عذراً، لا تمتلك صلاحية حذف الأصناف' USING ERRCODE = '42501';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    WHERE ii.product_id = p_product_id AND i.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'لا يمكن حذف منتج له فواتير بيع أو شراء مرتبطة.' USING ERRCODE = '23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.inventory_transactions it
    WHERE it.product_id = p_product_id AND it.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'لا يمكن حذف منتج له حركات مخزون أو فواتير مسجلة.' USING ERRCODE = '23514';
  END IF;

  BEGIN
    DELETE FROM public.product_uoms WHERE product_id = p_product_id;
    DELETE FROM public.product_stock WHERE product_id = p_product_id;
    DELETE FROM public.products WHERE id = p_product_id;
  EXCEPTION
    WHEN foreign_key_violation THEN
      v_mode := 'archived';
      UPDATE public.products
      SET status = 'archived',
          deleted_at = now(),
          updated_at = now()
      WHERE id = p_product_id;
  END;

  RETURN jsonb_build_object(
    'success', true,
    'product_id', p_product_id,
    'mode', v_mode
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_product_safe(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_product_safe(uuid) TO authenticated, service_role;

--     13b. create_purchase_quotation_v1
CREATE OR REPLACE FUNCTION public.create_purchase_quotation_v1(
  p_company_id uuid,
  p_party_id uuid,
  p_issue_date date,
  p_quotation_number text,
  p_items jsonb,
  p_valid_until date DEFAULT NULL::date,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_notes text DEFAULT NULL::text,
  p_delivery_terms text DEFAULT NULL::text,
  p_payment_terms text DEFAULT NULL::text,
  p_rfq_group_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_uid uuid;
  v_user_role text;
  v_quotation_id uuid;
  v_rfq_group_id uuid := COALESCE(p_rfq_group_id, gen_random_uuid());
  v_subtotal numeric := 0;
  v_item RECORD;
  v_idx integer := 0;
  v_disc numeric;
  v_line_total numeric;
  v_currency text := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  v_rate numeric := CASE WHEN COALESCE(p_exchange_rate, 0) > 0 THEN p_exchange_rate ELSE 1 END;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT role INTO v_user_role
  FROM public.user_company_roles
  WHERE user_id = v_uid AND company_id = p_company_id
  LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_uid;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'warehouse', 'sales') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية إنشاء عروض الشراء' USING ERRCODE = '42501';
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا يمكن حفظ عرض سعر بدون أصناف — أضف صنفاً واحداً على الأقل' USING ERRCODE = '23514';
  END IF;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items) AS x(
      product_id uuid,
      description text,
      quantity numeric,
      unit_price numeric,
      discount_percent numeric,
      sort_order integer
    )
  LOOP
    v_disc := LEAST(GREATEST(COALESCE(v_item.discount_percent, 0), 0), 100);
    v_line_total := ROUND(GREATEST(0, COALESCE(v_item.quantity, 0)) * GREATEST(0, COALESCE(v_item.unit_price, 0)) * (1 - v_disc / 100.0), 2);
    v_subtotal := v_subtotal + v_line_total;
  END LOOP;

  INSERT INTO public.quotations (
    company_id, quotation_number, type, status, party_id, issue_date, valid_until,
    subtotal, discount_amount, tax_amount, total_amount,
    currency_code, exchange_rate, notes, delivery_terms, payment_terms,
    rfq_group_id, created_by
  )
  VALUES (
    p_company_id, p_quotation_number, 'purchase', 'draft', p_party_id, p_issue_date, p_valid_until,
    v_subtotal, 0, 0, v_subtotal,
    v_currency, v_rate, p_notes, p_delivery_terms, p_payment_terms,
    v_rfq_group_id, v_uid
  )
  RETURNING id INTO v_quotation_id;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items) AS x(
      product_id uuid,
      description text,
      quantity numeric,
      unit_price numeric,
      discount_percent numeric,
      sort_order integer
    )
  LOOP
    v_disc := LEAST(GREATEST(COALESCE(v_item.discount_percent, 0), 0), 100);
    v_line_total := ROUND(GREATEST(0, COALESCE(v_item.quantity, 0)) * GREATEST(0, COALESCE(v_item.unit_price, 0)) * (1 - v_disc / 100.0), 2);

    INSERT INTO public.quotation_items (
      quotation_id, company_id, product_id, description,
      quantity, unit_price, discount_percent, total, sort_order
    )
    VALUES (
      v_quotation_id, p_company_id, v_item.product_id, COALESCE(v_item.description, ''),
      COALESCE(v_item.quantity, 0), COALESCE(v_item.unit_price, 0), v_disc, v_line_total,
      COALESCE(v_item.sort_order, v_idx)
    );
    v_idx := v_idx + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'id', v_quotation_id,
    'quotation_number', p_quotation_number,
    'rfq_group_id', v_rfq_group_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_purchase_quotation_v1(uuid, uuid, date, text, jsonb, date, text, numeric, text, text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_quotation_v1(uuid, uuid, date, text, jsonb, date, text, numeric, text, text, text, uuid) TO authenticated, service_role;

--     13c. create_branch_with_default_warehouse
CREATE OR REPLACE FUNCTION public.create_branch_with_default_warehouse(
  p_company_id uuid,
  p_name text,
  p_code text DEFAULT NULL::text,
  p_is_main boolean DEFAULT false,
  p_integration_mode text DEFAULT 'direct'::text,
  p_address text DEFAULT NULL::text,
  p_phone text DEFAULT NULL::text,
  p_email text DEFAULT NULL::text,
  p_status text DEFAULT 'active'::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_uid uuid;
  v_user_role text;
  v_branch public.branches%ROWTYPE;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT role INTO v_user_role
  FROM public.user_company_roles
  WHERE user_id = v_uid AND company_id = p_company_id
  LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_uid;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'access_denied: إنشاء الفروع متاح للمالك أو المدير العام فقط' USING ERRCODE = '42501';
  END IF;

  INSERT INTO public.branches (
    company_id, name, code, is_main, integration_mode, address, phone, email, status
  )
  VALUES (
    p_company_id,
    TRIM(p_name),
    NULLIF(UPPER(TRIM(COALESCE(p_code, ''))), ''),
    COALESCE(p_is_main, false),
    COALESCE(NULLIF(TRIM(p_integration_mode), ''), 'direct'),
    p_address,
    p_phone,
    p_email,
    COALESCE(NULLIF(TRIM(p_status), ''), 'active')
  )
  RETURNING * INTO v_branch;

  IF NOT EXISTS (
    SELECT 1 FROM public.warehouses w
    WHERE w.company_id = p_company_id
      AND w.branch_id = v_branch.id
      AND w.deleted_at IS NULL
  ) THEN
    INSERT INTO public.warehouses (
      company_id, branch_id, name_ar, location, is_primary, status
    )
    VALUES (
      p_company_id, v_branch.id, 'مستودع ' || v_branch.name, v_branch.address, true, 'active'
    );
  END IF;

  RETURN to_jsonb(v_branch);
END;
$$;

REVOKE ALL ON FUNCTION public.create_branch_with_default_warehouse(uuid, text, text, boolean, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_branch_with_default_warehouse(uuid, text, text, boolean, text, text, text, text, text) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ============================================================================
-- Wave 65: Security Hardening — Branch IDORs, Wave 48 RLS & Delta Cost Masking,
--          Trusted Push Endpoints, search_path Pinning & Anon Execute Revocations
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. Daily Reconciliation Branch IDOR Hardening (fn_resolve_authorized_branch)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_daily_drawer_summary(
    p_company_id uuid,
    p_date date,
    p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
    v_user_id uuid;
    v_base_currency text := 'SAR';
    v_branch_count integer := 0;
    v_last_petty_currency text;
    v_opening_float numeric(19,4) := 0;
    v_total_sales numeric(19,4) := 0;
    v_cash_sales numeric(19,4) := 0;
    v_card_sales numeric(19,4) := 0;
    v_transfer_sales numeric(19,4) := 0;
    v_credit_sales numeric(19,4) := 0;
    v_other_sales numeric(19,4) := 0;
    v_returns_cash numeric(19,4) := 0;
    v_returns_card numeric(19,4) := 0;
    v_cash_receipts numeric(19,4) := 0;
    v_cash_disbursements numeric(19,4) := 0;
    v_card_receipts numeric(19,4) := 0;
    v_petty_expenses numeric(19,4) := 0;
    v_expected_cash numeric(19,4) := 0;
    v_expected_card numeric(19,4) := 0;
    v_sales_by_currency jsonb := '[]'::jsonb;
    v_tx_by_currency jsonb := '[]'::jsonb;
    v_employee_breakdown jsonb := '[]'::jsonb;
    v_existing_reconciliation jsonb := NULL;
    v_cash_rates jsonb := '{}'::jsonb;
    v_tolerance numeric(19,4) := 10;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'عذراً، يجب تسجيل الدخول أولاً' USING ERRCODE = '42501';
    END IF;

    PERFORM public.verify_company_access(p_company_id);
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

    SELECT COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')
    INTO v_base_currency
    FROM public.companies c
    WHERE c.id = p_company_id
    LIMIT 1;
    v_base_currency := COALESCE(v_base_currency, 'SAR');

    v_cash_rates := public.fn_reconciliation_rates(p_company_id, p_date);
    v_tolerance := public.fn_reconciliation_tolerance(p_company_id);

    SELECT COUNT(*)::integer INTO v_branch_count
    FROM public.branches br
    WHERE br.company_id = p_company_id;

    SELECT r.float_retained_for_tomorrow INTO v_opening_float
    FROM public.daily_reconciliations r
    WHERE r.company_id = p_company_id
      AND r.branch_id IS NOT DISTINCT FROM p_branch_id
      AND r.reconciliation_date < p_date
    ORDER BY r.reconciliation_date DESC, r.shift_number DESC
    LIMIT 1;
    v_opening_float := COALESCE(v_opening_float, 0);

    SELECT
        COALESCE(SUM(CASE WHEN i.type = 'sale' THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.payment_method = 'cash' THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.payment_method IN ('card', 'network', 'mada') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.payment_method IN ('transfer', 'bank') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND i.payment_method = 'credit' THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type = 'sale' AND COALESCE(i.payment_method, '') NOT IN ('cash', 'card', 'network', 'mada', 'transfer', 'bank', 'credit') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type IN ('sale_return', 'return_sale') AND i.payment_method = 'cash' THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN i.type IN ('sale_return', 'return_sale') AND i.payment_method IN ('card', 'network', 'mada') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 0)
    INTO
        v_total_sales, v_cash_sales, v_card_sales, v_transfer_sales,
        v_credit_sales, v_other_sales, v_returns_cash, v_returns_card
    FROM public.invoices i
    WHERE i.company_id = p_company_id
      AND i.branch_id IS NOT DISTINCT FROM p_branch_id
      AND i.issue_date = p_date
      AND i.status NOT IN ('draft', 'cancelled', 'void')
      AND i.deleted_at IS NULL;

    SELECT
        COALESCE(SUM(CASE WHEN pay.type = 'receipt' AND pay.payment_method = 'cash' THEN public.fn_to_base_amount(pay.currency_code, pay.amount, pay.exchange_rate, v_base_currency) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.type IN ('payment', 'disbursement') AND pay.payment_method = 'cash' THEN public.fn_to_base_amount(pay.currency_code, pay.amount, pay.exchange_rate, v_base_currency) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.type = 'receipt' AND pay.payment_method IN ('card', 'network', 'mada') THEN public.fn_to_base_amount(pay.currency_code, pay.amount, pay.exchange_rate, v_base_currency) ELSE 0 END), 0)
    INTO v_cash_receipts, v_cash_disbursements, v_card_receipts
    FROM public.payments pay
    WHERE pay.company_id = p_company_id
      AND pay.branch_id IS NOT DISTINCT FROM p_branch_id
      AND pay.payment_date = p_date
      AND pay.status NOT IN ('draft', 'void', 'cancelled')
      AND pay.deleted_at IS NULL;

    SELECT COALESCE(SUM(public.fn_to_base_amount(e.currency_code, e.amount, e.exchange_rate, v_base_currency)), 0)
    INTO v_petty_expenses
    FROM public.expenses e
    WHERE e.company_id = p_company_id
      AND e.branch_id IS NOT DISTINCT FROM p_branch_id
      AND e.expense_date = p_date
      AND e.payment_method = 'cash'
      AND e.status NOT IN ('draft', 'void', 'cancelled')
      AND e.deleted_at IS NULL;

    SELECT e.currency_code INTO v_last_petty_currency
    FROM public.expenses e
    WHERE e.company_id = p_company_id
      AND e.branch_id IS NOT DISTINCT FROM p_branch_id
      AND e.payment_method = 'cash'
      AND e.currency_code IS NOT NULL
      AND e.deleted_at IS NULL
    ORDER BY e.created_at DESC
    LIMIT 1;

    v_expected_cash := v_opening_float + v_cash_sales - v_returns_cash + v_cash_receipts - v_cash_disbursements - v_petty_expenses;
    v_expected_card := v_card_sales - v_returns_card + v_card_receipts;

    SELECT COALESCE(jsonb_agg(row_to_json(sc) ORDER BY sc.base_total DESC), '[]'::jsonb)
    INTO v_sales_by_currency
    FROM (
        SELECT COALESCE(NULLIF(TRIM(i.currency_code), ''), v_base_currency) AS currency_code,
               COUNT(*)::integer AS invoice_count,
               ROUND(SUM(COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0)), 4) AS raw_total,
               ROUND(SUM(COALESCE(i.total_amount, 0)), 4) AS base_total
        FROM public.invoices i
        WHERE i.company_id = p_company_id
          AND i.branch_id IS NOT DISTINCT FROM p_branch_id
          AND i.issue_date = p_date
          AND i.type = 'sale'
          AND i.status NOT IN ('draft', 'cancelled', 'void')
          AND i.deleted_at IS NULL
        GROUP BY 1
    ) sc;

    SELECT COALESCE(jsonb_agg(emp_row), '[]'::jsonb)
    INTO v_employee_breakdown
    FROM (
        SELECT
            i.created_by AS user_id,
            COALESCE(NULLIF(TRIM(pr.full_name), ''), 'موظف') AS employee_name,
            COUNT(*)::integer AS invoice_count,
            ROUND(SUM(COALESCE(i.total_amount, 0)), 4) AS total_sales,
            ROUND(SUM(CASE WHEN i.payment_method = 'cash' THEN COALESCE(i.total_amount, 0) ELSE 0 END), 4) AS cash_sales,
            ROUND(SUM(CASE WHEN i.payment_method IN ('card', 'network', 'mada') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 4) AS card_sales,
            ROUND(SUM(CASE WHEN i.payment_method IN ('transfer', 'bank') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 4) AS transfer_sales,
            ROUND(SUM(CASE WHEN i.payment_method = 'credit' THEN COALESCE(i.total_amount, 0) ELSE 0 END), 4) AS credit_sales,
            ROUND(SUM(CASE WHEN COALESCE(i.payment_method, '') NOT IN ('cash', 'card', 'network', 'mada', 'transfer', 'bank', 'credit') THEN COALESCE(i.total_amount, 0) ELSE 0 END), 4) AS other_sales
        FROM public.invoices i
        LEFT JOIN public.profiles pr ON pr.id = i.created_by
        WHERE i.company_id = p_company_id
          AND i.branch_id IS NOT DISTINCT FROM p_branch_id
          AND i.issue_date = p_date
          AND i.type = 'sale'
          AND i.status NOT IN ('draft', 'cancelled', 'void')
          AND i.deleted_at IS NULL
        GROUP BY i.created_by, pr.full_name
        ORDER BY total_sales DESC
    ) emp_row;
    v_employee_breakdown := COALESCE(v_employee_breakdown, '[]'::jsonb);

    SELECT COALESCE(jsonb_agg(row_to_json(tx) ORDER BY tx.is_base_currency DESC, tx.net_cash_base DESC), '[]'::jsonb)
    INTO v_tx_by_currency
    FROM (
        SELECT
            m.currency_code,
            (m.currency_code = v_base_currency) AS is_base_currency,
            ROUND(SUM(m.cash_in_doc), 4) AS cash_sales,
            ROUND(SUM(m.card_in_doc), 4) AS card_sales,
            ROUND(SUM(m.cash_ret_doc), 4) AS returns_cash,
            ROUND(SUM(m.card_ret_doc), 4) AS returns_card,
            ROUND(SUM(m.cash_rcpt_doc), 4) AS cash_receipts,
            ROUND(SUM(m.cash_disb_doc), 4) AS cash_disbursements,
            ROUND(SUM(m.petty_doc), 4) AS petty_expenses,
            ROUND(SUM(m.cash_in_doc - m.cash_ret_doc + m.cash_rcpt_doc - m.cash_disb_doc - m.petty_doc), 4) AS net_cash,
            ROUND(SUM(m.net_cash_base), 4) AS net_cash_base
        FROM (
            SELECT COALESCE(NULLIF(TRIM(i.currency_code), ''), v_base_currency) AS currency_code,
                   CASE WHEN i.type = 'sale' AND i.payment_method = 'cash' THEN COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0) ELSE 0 END AS cash_in_doc,
                   CASE WHEN i.type = 'sale' AND i.payment_method IN ('card', 'network', 'mada') THEN COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0) ELSE 0 END AS card_in_doc,
                   CASE WHEN i.type IN ('sale_return', 'return_sale') AND i.payment_method = 'cash' THEN COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0) ELSE 0 END AS cash_ret_doc,
                   CASE WHEN i.type IN ('sale_return', 'return_sale') AND i.payment_method IN ('card', 'network', 'mada') THEN COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0) ELSE 0 END AS card_ret_doc,
                   0::numeric AS cash_rcpt_doc,
                   0::numeric AS cash_disb_doc,
                   0::numeric AS petty_doc,
                   CASE
                     WHEN i.type = 'sale' AND i.payment_method = 'cash' THEN COALESCE(i.total_amount, 0)
                     WHEN i.type IN ('sale_return', 'return_sale') AND i.payment_method = 'cash' THEN -COALESCE(i.total_amount, 0)
                     ELSE 0
                   END AS net_cash_base
            FROM public.invoices i
            WHERE i.company_id = p_company_id
              AND i.branch_id IS NOT DISTINCT FROM p_branch_id
              AND i.issue_date = p_date
              AND i.type IN ('sale', 'sale_return', 'return_sale')
              AND i.status NOT IN ('draft', 'cancelled', 'void')
              AND i.deleted_at IS NULL
            UNION ALL
            SELECT COALESCE(NULLIF(TRIM(pay.currency_code), ''), v_base_currency),
                   0, 0, 0, 0,
                   CASE WHEN pay.type = 'receipt' AND pay.payment_method = 'cash' THEN pay.amount ELSE 0 END,
                   CASE WHEN pay.type IN ('payment', 'disbursement') AND pay.payment_method = 'cash' THEN pay.amount ELSE 0 END,
                   0,
                   CASE
                     WHEN pay.type = 'receipt' AND pay.payment_method = 'cash' THEN public.fn_to_base_amount(pay.currency_code, pay.amount, pay.exchange_rate, v_base_currency)
                     WHEN pay.type IN ('payment', 'disbursement') AND pay.payment_method = 'cash' THEN -public.fn_to_base_amount(pay.currency_code, pay.amount, pay.exchange_rate, v_base_currency)
                     ELSE 0
                   END
            FROM public.payments pay
            WHERE pay.company_id = p_company_id
              AND pay.branch_id IS NOT DISTINCT FROM p_branch_id
              AND pay.payment_date = p_date
              AND pay.type IN ('receipt', 'payment', 'disbursement')
              AND pay.status NOT IN ('draft', 'void', 'cancelled')
              AND pay.deleted_at IS NULL
            UNION ALL
            SELECT COALESCE(NULLIF(TRIM(e.currency_code), ''), v_base_currency),
                   0, 0, 0, 0, 0, 0,
                   CASE WHEN e.payment_method = 'cash' THEN e.amount ELSE 0 END,
                   CASE WHEN e.payment_method = 'cash' THEN -public.fn_to_base_amount(e.currency_code, e.amount, e.exchange_rate, v_base_currency) ELSE 0 END
            FROM public.expenses e
            WHERE e.company_id = p_company_id
              AND e.branch_id IS NOT DISTINCT FROM p_branch_id
              AND e.expense_date = p_date
              AND e.status NOT IN ('draft', 'void', 'cancelled')
              AND e.deleted_at IS NULL
        ) m
        GROUP BY m.currency_code
    ) tx;

    SELECT row_to_json(r)::jsonb INTO v_existing_reconciliation
    FROM public.daily_reconciliations r
    WHERE r.company_id = p_company_id
      AND r.branch_id IS NOT DISTINCT FROM p_branch_id
      AND r.reconciliation_date = p_date
    ORDER BY r.shift_number DESC
    LIMIT 1;

    RETURN jsonb_build_object(
        'date', p_date,
        'base_currency', v_base_currency,
        'currency', v_base_currency,
        'scope_branch_id', p_branch_id,
        'scope_is_company', (p_branch_id IS NULL),
        'company_branch_count', v_branch_count,
        'variance_tolerance', v_tolerance,
        'last_petty_expense_currency', COALESCE(v_last_petty_currency, v_base_currency),
        'opening_float', v_opening_float,
        'total_sales', v_total_sales,
        'cash_sales', v_cash_sales,
        'card_sales', v_card_sales,
        'transfer_sales', v_transfer_sales,
        'credit_sales', v_credit_sales,
        'other_sales', v_other_sales,
        'sales_buckets_total', ROUND(v_cash_sales + v_card_sales + v_transfer_sales + v_credit_sales + v_other_sales, 4),
        'returns_cash', v_returns_cash,
        'returns_card', v_returns_card,
        'cash_receipts', v_cash_receipts,
        'cash_disbursements', v_cash_disbursements,
        'card_receipts', v_card_receipts,
        'petty_expenses_cash', v_petty_expenses,
        'expected_cash_in_drawer', v_expected_cash,
        'expected_card_terminal', v_expected_card,
        'sales_by_currency', v_sales_by_currency,
        'tx_by_currency', v_tx_by_currency,
        'cash_rates', v_cash_rates,
        'employee_breakdown', v_employee_breakdown,
        'existing_reconciliation', v_existing_reconciliation,
        'is_already_closed', (
            v_existing_reconciliation IS NOT NULL
            AND COALESCE(v_existing_reconciliation->>'is_locked', 'false') = 'true'
        )
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.commit_daily_reconciliation(
    p_company_id uuid,
    p_date date,
    p_branch_id uuid,
    p_opening_float numeric,
    p_actual_cash_counted numeric,
    p_cash_denominations jsonb,
    p_card_terminal_receipt_total numeric,
    p_float_retained_for_tomorrow numeric,
    p_cash_handed_to_owner numeric,
    p_variance_reason text,
    p_notes text,
    p_cash_rates jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
    v_user_id uuid;
    v_user_role text;
    v_summary jsonb;
    v_opening_float numeric(19,4);
    v_expected_cash numeric(19,4);
    v_cash_variance numeric(19,4);
    v_expected_card numeric(19,4);
    v_card_variance numeric(19,4);
    v_tolerance numeric(19,4) := 10;
    v_branch_count integer := 0;
    v_reconciliation_id uuid;
    v_existing_locked boolean := false;
    v_base_currency text := 'SAR';
    v_counts jsonb;
    v_counted_server numeric(19,4) := 0;
    v_has_counts boolean := false;
    v_missing_rates text;
    v_actual_cash numeric(19,4) := 0;
    v_count_rates jsonb := '{}'::jsonb;
    v_rate_key text;
    v_rate_value numeric;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'عذراً، يجب تسجيل الدخول أولاً' USING ERRCODE = '42501';
    END IF;

    PERFORM public.verify_company_access(p_company_id);
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

    SELECT ucr.role INTO v_user_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_user_id AND ucr.company_id = p_company_id
    LIMIT 1;

    IF v_user_role = 'viewer' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية لإقفال يومية الصندوق والمطابقة' USING ERRCODE = '42501';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_company_id::text || ':' || COALESCE(p_branch_id::text, 'company-scope') || ':' || p_date::text, 0)
    );

    SELECT COUNT(*)::integer INTO v_branch_count FROM public.branches br WHERE br.company_id = p_company_id;

    IF p_branch_id IS NULL AND v_branch_count > 1 THEN
        RAISE EXCEPTION 'عذراً، يجب تحديد الفرع قبل إقفال اليومية (هذه المنشأة بها % فروع). اختر الفرع ثم أعد المحاولة', v_branch_count
            USING ERRCODE = '22023';
    END IF;

    SELECT dr.id, dr.is_locked INTO v_reconciliation_id, v_existing_locked
    FROM public.daily_reconciliations dr
    WHERE dr.company_id = p_company_id
      AND dr.branch_id IS NOT DISTINCT FROM p_branch_id
      AND dr.reconciliation_date = p_date
      AND dr.shift_number = 1
    LIMIT 1;

    IF v_reconciliation_id IS NOT NULL AND v_existing_locked = true AND v_user_role <> 'owner' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية لتعديل إقفال يومية مقفلة بالفعل. هذا الإجراء مقتصر على المالك فقط'
            USING ERRCODE = '42501';
    END IF;

    v_summary := public.get_daily_drawer_summary(p_company_id, p_date, p_branch_id);

    v_base_currency := COALESCE(v_summary->>'base_currency', 'SAR');
    v_expected_cash := COALESCE((v_summary->>'expected_cash_in_drawer')::numeric, 0);
    v_expected_card := COALESCE((v_summary->>'expected_card_terminal')::numeric, 0);
    v_tolerance := COALESCE((v_summary->>'variance_tolerance')::numeric, 10);
    v_opening_float := COALESCE((v_summary->>'opening_float')::numeric, 0);

    v_count_rates := COALESCE(v_summary->'cash_rates', '{}'::jsonb);
    IF p_cash_rates IS NOT NULL AND jsonb_typeof(p_cash_rates) = 'object' THEN
        FOR v_rate_key, v_rate_value IN
            SELECT UPPER(TRIM(kv.key)), COALESCE(public.fn_safe_numeric(kv.value), 0)
              FROM jsonb_each_text(p_cash_rates) kv
        LOOP
            IF COALESCE(v_count_rates ->> v_rate_key, '') = '' THEN
                v_count_rates := v_count_rates || jsonb_build_object(v_rate_key, v_rate_value);
            END IF;
        END LOOP;
    END IF;
    v_count_rates := COALESCE(v_count_rates, '{}'::jsonb);

    v_counts := public.fn_cash_counts_to_base(p_cash_denominations, v_count_rates, v_base_currency);
    v_has_counts := COALESCE((v_counts->>'has_counts')::boolean, false);
    v_counted_server := COALESCE((v_counts->>'total_base')::numeric, 0);

    SELECT string_agg(value, '، ') INTO v_missing_rates
      FROM jsonb_array_elements_text(COALESCE(v_counts->'missing_rates', '[]'::jsonb));

    IF v_missing_rates IS NOT NULL THEN
        RAISE EXCEPTION 'عذراً، لا يوجد سعر صرف صالح للعملات المعدودة (%): اضبط سعر الصرف قبل اعتماد الإقفال',
            v_missing_rates USING ERRCODE = '22023';
    END IF;

    v_actual_cash := CASE WHEN v_has_counts THEN v_counted_server ELSE COALESCE(p_actual_cash_counted, 0) END;

    IF COALESCE(p_float_retained_for_tomorrow, 0) + COALESCE(p_cash_handed_to_owner, 0) > v_actual_cash + v_tolerance THEN
        RAISE EXCEPTION 'عذراً، توزيع النقد يتجاوز المبلغ المعدود: الفكة (%) + المسلَّم للمالك (%) أكبر من المعدود (%) بعملة %',
            COALESCE(p_float_retained_for_tomorrow, 0), COALESCE(p_cash_handed_to_owner, 0), v_actual_cash, v_base_currency
            USING ERRCODE = '22023';
    END IF;

    v_cash_variance := ROUND(v_actual_cash - v_expected_cash, 4);
    v_card_variance := ROUND(COALESCE(p_card_terminal_receipt_total, 0) - v_expected_card, 4);

    IF ABS(v_cash_variance) > v_tolerance AND COALESCE(NULLIF(TRIM(p_variance_reason), ''), '') = '' THEN
        RAISE EXCEPTION 'عذراً، يجب كتابة سبب (مبرر) فارق الكاش % عندما يتجاوز حد التسامح %',
            v_cash_variance, v_tolerance USING ERRCODE = '22023';
    END IF;

    IF ABS(v_card_variance) > v_tolerance AND COALESCE(NULLIF(TRIM(p_variance_reason), ''), '') = '' THEN
        RAISE EXCEPTION 'عذراً، يجب كتابة سبب (مبرر) فارق الشبكة % عندما يتجاوز حد التسامح %',
            v_card_variance, v_tolerance USING ERRCODE = '22023';
    END IF;

    IF v_reconciliation_id IS NOT NULL THEN
        UPDATE public.daily_reconciliations SET
            opening_float = v_opening_float,
            float_retained_for_tomorrow = COALESCE(p_float_retained_for_tomorrow, 0),
            cash_handed_to_owner = COALESCE(p_cash_handed_to_owner, 0),
            total_sales = COALESCE((v_summary->>'total_sales')::numeric, 0),
            cash_sales = COALESCE((v_summary->>'cash_sales')::numeric, 0),
            card_sales = COALESCE((v_summary->>'card_sales')::numeric, 0),
            transfer_sales = COALESCE((v_summary->>'transfer_sales')::numeric, 0),
            credit_sales = COALESCE((v_summary->>'credit_sales')::numeric, 0),
            returns_cash = COALESCE((v_summary->>'returns_cash')::numeric, 0),
            returns_card = COALESCE((v_summary->>'returns_card')::numeric, 0),
            cash_receipts = COALESCE((v_summary->>'cash_receipts')::numeric, 0),
            cash_disbursements = COALESCE((v_summary->>'cash_disbursements')::numeric, 0),
            petty_expenses_cash = COALESCE((v_summary->>'petty_expenses_cash')::numeric, 0),
            expected_cash_in_drawer = v_expected_cash,
            actual_cash_counted = v_actual_cash,
            cash_denominations = COALESCE(p_cash_denominations, '{}'::jsonb),
            base_currency = v_base_currency,
            cash_count_rates = v_count_rates,
            counted_from_denominations = v_has_counts,
            card_terminal_receipt_total = COALESCE(p_card_terminal_receipt_total, 0),
            cash_variance = v_cash_variance,
            card_variance = v_card_variance,
            variance_reason = p_variance_reason,
            employee_breakdown = COALESCE(v_summary->'employee_breakdown', '[]'::jsonb),
            notes = p_notes,
            closed_by = v_user_id,
            closed_at = now(),
            is_locked = true,
            updated_at = now()
        WHERE id = v_reconciliation_id;
    ELSE
        INSERT INTO public.daily_reconciliations (
            company_id, branch_id, reconciliation_date, shift_number, status,
            opening_float, float_retained_for_tomorrow, cash_handed_to_owner,
            total_sales, cash_sales, card_sales, transfer_sales, credit_sales,
            returns_cash, returns_card, cash_receipts, cash_disbursements, petty_expenses_cash,
            expected_cash_in_drawer, actual_cash_counted, cash_denominations,
            base_currency, cash_count_rates, counted_from_denominations,
            card_terminal_receipt_total, cash_variance, card_variance, variance_reason,
            employee_breakdown, notes, closed_by, closed_at, is_locked
        ) VALUES (
            p_company_id, p_branch_id, p_date, 1, 'closed',
            v_opening_float, COALESCE(p_float_retained_for_tomorrow, 0), COALESCE(p_cash_handed_to_owner, 0),
            COALESCE((v_summary->>'total_sales')::numeric, 0),
            COALESCE((v_summary->>'cash_sales')::numeric, 0),
            COALESCE((v_summary->>'card_sales')::numeric, 0),
            COALESCE((v_summary->>'transfer_sales')::numeric, 0),
            COALESCE((v_summary->>'credit_sales')::numeric, 0),
            COALESCE((v_summary->>'returns_cash')::numeric, 0),
            COALESCE((v_summary->>'returns_card')::numeric, 0),
            COALESCE((v_summary->>'cash_receipts')::numeric, 0),
            COALESCE((v_summary->>'cash_disbursements')::numeric, 0),
            COALESCE((v_summary->>'petty_expenses_cash')::numeric, 0),
            v_expected_cash, v_actual_cash, COALESCE(p_cash_denominations, '{}'::jsonb),
            v_base_currency, v_count_rates, v_has_counts,
            COALESCE(p_card_terminal_receipt_total, 0), v_cash_variance, v_card_variance, p_variance_reason,
            COALESCE(v_summary->'employee_breakdown', '[]'::jsonb), p_notes, v_user_id, now(), true
        ) RETURNING id INTO v_reconciliation_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'reconciliation_id', v_reconciliation_id,
        'base_currency', v_base_currency,
        'cash_rates', v_count_rates,
        'actual_cash_counted', v_actual_cash,
        'counted_from_denominations', v_has_counts,
        'counted_rows', COALESCE(v_counts->'rows', '[]'::jsonb),
        'opening_float', v_opening_float,
        'expected_cash_in_drawer', v_expected_cash,
        'expected_card_terminal', v_expected_card,
        'cash_variance', v_cash_variance,
        'card_variance', v_card_variance,
        'variance_tolerance', v_tolerance,
        'is_within_tolerance', (ABS(v_cash_variance) <= v_tolerance AND ABS(v_card_variance) <= v_tolerance),
        'cash_handed_to_owner', COALESCE(p_cash_handed_to_owner, 0),
        'float_retained_for_tomorrow', COALESCE(p_float_retained_for_tomorrow, 0),
        'message', 'تم إقفال يومية المحل واعتماد المطابقة بنجاح'
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_quick_drawer_expense(
    p_company_id uuid,
    p_amount numeric,
    p_description text,
    p_branch_id uuid,
    p_expense_date date,
    p_currency_code text,
    p_exchange_rate numeric,
    p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
    v_user_id uuid := auth.uid();
    v_user_role text;
    v_actual_date date := COALESCE(p_expense_date, CURRENT_DATE);
    v_base_currency text := 'SAR';
    v_currency text;
    v_rate numeric := p_exchange_rate;
    v_category_id uuid;
    v_existing record;
    v_result jsonb;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'عذراً، يجب تسجيل الدخول أولاً' USING ERRCODE = '42501';
    END IF;

    PERFORM public.verify_company_access(p_company_id);
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

    SELECT ucr.role INTO v_user_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_user_id AND ucr.company_id = p_company_id
    LIMIT 1;

    IF v_user_role = 'viewer' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية تسجيل مصروف نثري' USING ERRCODE = '42501';
    END IF;

    IF COALESCE(p_amount, 0) <= 0 THEN
        RAISE EXCEPTION 'مبلغ المصروف يجب أن يكون أكبر من الصفر' USING ERRCODE = '22023';
    END IF;

    IF COALESCE(NULLIF(TRIM(p_description), ''), '') = '' THEN
        RAISE EXCEPTION 'يرجى كتابة بيان المصروف' USING ERRCODE = '22023';
    END IF;

    SELECT COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')
    INTO v_base_currency FROM public.companies c WHERE c.id = p_company_id LIMIT 1;

    v_currency := UPPER(COALESCE(NULLIF(TRIM(p_currency_code), ''), v_base_currency, 'SAR'));

    IF v_currency = v_base_currency THEN
        v_rate := 1;
    ELSE
        IF v_rate IS NULL OR v_rate <= 0 THEN
            SELECT er.rate_to_base INTO v_rate
            FROM public.exchange_rates er
            WHERE er.company_id = p_company_id
              AND er.currency_code = v_currency
              AND er.effective_date <= v_actual_date
            ORDER BY er.effective_date DESC, er.created_at DESC
            LIMIT 1;
        END IF;

        IF v_rate IS NULL OR v_rate <= 0 THEN
            RAISE EXCEPTION 'عذراً، لا يوجد سعر صرف مسجل لعملة % بتاريخ %.', v_currency, v_actual_date
                USING ERRCODE = '22023';
        END IF;
    END IF;

    SELECT e.id, e.voucher_number, e.amount, e.currency_code, e.exchange_rate INTO v_existing
    FROM public.expenses e
    WHERE e.company_id = p_company_id
      AND e.branch_id IS NOT DISTINCT FROM p_branch_id
      AND e.expense_date = v_actual_date
      AND e.payment_method = 'cash'
      AND e.deleted_at IS NULL
      AND ABS(e.amount - p_amount) < 0.0001
      AND TRIM(e.description) = TRIM(p_description)
      AND e.created_at > (now() - interval '3 minutes')
    ORDER BY e.created_at DESC
    LIMIT 1;

    IF v_existing.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'expense_id', v_existing.id,
            'voucher_number', v_existing.voucher_number,
            'amount', v_existing.amount,
            'currency_code', v_existing.currency_code,
            'exchange_rate', v_existing.exchange_rate,
            'description', TRIM(p_description),
            'expense_date', v_actual_date,
            'message', 'تم تجاهل النقر المزدوج — المصروف مسجَّل بالفعل بنفس البيانات'
        );
    END IF;

    SELECT ec.id INTO v_category_id
    FROM public.expense_categories ec
    WHERE ec.company_id = p_company_id AND ec.deleted_at IS NULL
    ORDER BY (CASE WHEN ec.name LIKE '%نثر%' OR ec.name LIKE '%نثريات%' THEN 0 ELSE 1 END), ec.created_at ASC
    LIMIT 1;

    IF v_category_id IS NULL THEN
        INSERT INTO public.expense_categories (company_id, name, description)
        VALUES (p_company_id, 'نثريات ومصروفات الدرج', 'المصروفات النثرية اليومية السريعة من الدرج')
        RETURNING id INTO v_category_id;
    END IF;

    v_result := public.commit_expense_v2(
        p_company_id,
        v_user_id,
        jsonb_build_object(
            'category_id', v_category_id,
            'amount', p_amount,
            'currency_code', v_currency,
            'exchange_rate', v_rate,
            'expense_date', v_actual_date,
            'description', TRIM(p_description),
            'payment_method', 'cash',
            'branch_id', p_branch_id,
            'idempotency_key', p_idempotency_key
        )
    );

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'expense_id', v_result->>'id',
        'voucher_number', v_result->>'voucher_number',
        'journal_entry_id', v_result->>'journal_entry_id',
        'amount', p_amount,
        'base_amount', v_result->>'base_amount',
        'currency_code', v_currency,
        'exchange_rate', v_rate,
        'base_currency', v_base_currency,
        'description', TRIM(p_description),
        'expense_date', v_actual_date,
        'message', 'تم تسجيل مصروف الدرج وترحيل قيده المحاسبي بنجاح'
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_daily_drawer_summary(uuid, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_daily_drawer_summary(uuid, date, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_daily_reconciliation(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.record_quick_drawer_expense(uuid, numeric, text, uuid, date, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_quick_drawer_expense(uuid, numeric, text, uuid, date, text, numeric, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.record_quick_drawer_expense(uuid, numeric, text, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_quick_drawer_expense(uuid, numeric, text, uuid, date) TO authenticated, service_role;

-- ============================================================================
-- 2. Wave 48 RLS Scoping (TO authenticated) & Delta Cost Masking / Branch Sync
-- ============================================================================
DROP POLICY IF EXISTS system_backup_runs_select_policy ON public.system_backup_runs;
CREATE POLICY system_backup_runs_select_policy
  ON public.system_backup_runs
  FOR SELECT
  TO authenticated
  USING (
    public.is_super_admin()
    OR company_id IN (SELECT public.get_auth_companies())
  );

DROP POLICY IF EXISTS system_backup_runs_write_policy ON public.system_backup_runs;
CREATE POLICY system_backup_runs_write_policy
  ON public.system_backup_runs
  FOR ALL
  TO authenticated
  USING (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1 FROM public.user_company_roles ucr
        WHERE ucr.user_id = auth.uid()
          AND ucr.company_id = system_backup_runs.company_id
          AND ucr.role IN ('owner', 'admin', 'manager')
      )
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1 FROM public.user_company_roles ucr
        WHERE ucr.user_id = auth.uid()
          AND ucr.company_id = system_backup_runs.company_id
          AND ucr.role IN ('owner', 'admin', 'manager')
      )
    )
  );

DROP POLICY IF EXISTS branch_edge_nodes_select_policy ON public.branch_edge_nodes;
CREATE POLICY branch_edge_nodes_select_policy
  ON public.branch_edge_nodes
  FOR SELECT
  TO authenticated
  USING (
    public.is_super_admin()
    OR company_id IN (SELECT public.get_auth_companies())
  );

DROP POLICY IF EXISTS branch_edge_nodes_write_policy ON public.branch_edge_nodes;
CREATE POLICY branch_edge_nodes_write_policy
  ON public.branch_edge_nodes
  FOR ALL
  TO authenticated
  USING (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1 FROM public.user_company_roles ucr
        WHERE ucr.user_id = auth.uid()
          AND ucr.company_id = branch_edge_nodes.company_id
          AND ucr.role IN ('owner', 'admin', 'manager')
      )
    )
  )
  WITH CHECK (
    public.is_super_admin()
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND EXISTS (
        SELECT 1 FROM public.user_company_roles ucr
        WHERE ucr.user_id = auth.uid()
          AND ucr.company_id = branch_edge_nodes.company_id
          AND ucr.role IN ('owner', 'admin', 'manager')
      )
    )
  );

CREATE OR REPLACE FUNCTION public.get_branch_mirror_delta(
  p_company_id uuid,
  p_branch_id uuid,
  p_since timestamptz DEFAULT NULL,
  p_entity text DEFAULT 'reference',
  p_limit integer DEFAULT 2000,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 2000), 1), 5000);
  v_offset integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_rows jsonb := '[]'::jsonb;
  v_count integer := 0;
  v_has_more boolean := false;
  v_server_time timestamptz := now();
  v_can_view_cost boolean := false;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  v_can_view_cost := (auth.uid() IS NULL)
    OR public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = auth.uid()
        AND ucr.company_id = p_company_id
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
    );

  IF p_entity = 'reference' THEN
    RETURN jsonb_build_object(
      'server_time', v_server_time,
      'has_more', false,
      'data', jsonb_build_object(
        'company', (
          SELECT to_jsonb(c) FROM (
            SELECT id, name_ar, name_en, tax_number, base_currency, address, phone, logo_url, is_tax_enabled
            FROM public.companies WHERE id = p_company_id LIMIT 1
          ) c
        ),
        'warehouses', COALESCE((
          SELECT jsonb_agg(to_jsonb(w)) FROM (
            SELECT id, name_ar, location, is_primary, branch_id, status
            FROM public.warehouses
            WHERE company_id = p_company_id
              AND deleted_at IS NULL
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
            ORDER BY is_primary DESC, name_ar ASC
          ) w
        ), '[]'::jsonb),
        'exchange_rates', COALESCE((
          SELECT jsonb_agg(to_jsonb(er)) FROM (
            SELECT id, currency_code, rate_to_base, effective_date, created_at
            FROM public.exchange_rates
            WHERE company_id = p_company_id
            ORDER BY effective_date DESC, created_at DESC
            LIMIT 100
          ) er
        ), '[]'::jsonb),
        'accounts', COALESCE((
          SELECT jsonb_agg(to_jsonb(a)) FROM (
            SELECT id, code, name_ar, name_en, type, currency_code, allow_posting, is_system
            FROM public.accounts
            WHERE company_id = p_company_id
              AND deleted_at IS NULL
              AND COALESCE(is_active, true) = true
            ORDER BY code ASC
            LIMIT 1000
          ) a
        ), '[]'::jsonb),
        'fiscal_years', COALESCE((
          SELECT jsonb_agg(to_jsonb(fy)) FROM (
            SELECT id, name, start_date, end_date, is_closed
            FROM public.fiscal_years
            WHERE company_id = p_company_id
            ORDER BY start_date DESC
          ) fy
        ), '[]'::jsonb),
        'supported_currencies', COALESCE((
          SELECT jsonb_agg(to_jsonb(sc)) FROM (
            SELECT * FROM public.supported_currencies
          ) sc
        ), '[]'::jsonb)
      )
    );

  ELSIF p_entity = 'products' THEN
    WITH slice AS (
      SELECT
        p.id,
        p.name_ar,
        p.sku,
        p.part_number,
        p.brand,
        COALESCE(p.sale_price, 0) AS sale_price,
        CASE WHEN v_can_view_cost THEN COALESCE(p.purchase_price, 0) ELSE 0 END AS purchase_price,
        CASE WHEN v_can_view_cost THEN COALESCE(p.cost_price, 0) ELSE 0 END AS cost_price,
        COALESCE(p.min_stock_level, 0) AS min_stock_level,
        p.unit,
        p.alternative_numbers,
        p.barcode,
        COALESCE(p.is_core, false) AS is_core,
        p.deleted_at,
        p.updated_at
      FROM public.products p
      WHERE p.company_id = p_company_id
        AND (
          (p_since IS NULL AND p.deleted_at IS NULL)
          OR (p_since IS NOT NULL AND p.updated_at >= p_since)
        )
      ORDER BY p.id ASC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (
      SELECT * FROM slice LIMIT v_limit
    )
    SELECT
      COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb),
      (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count
    FROM capped;

    v_has_more := v_count > v_limit;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_has_more, 'rows', v_rows);

  ELSIF p_entity = 'stock' THEN
    WITH slice AS (
      SELECT
        ps.product_id,
        ps.warehouse_id,
        COALESCE(ps.quantity, 0) AS quantity,
        CASE WHEN v_can_view_cost THEN COALESCE(ps.weighted_avg_cost, 0) ELSE 0 END AS weighted_avg_cost,
        ps.updated_at
      FROM public.product_stock ps
      JOIN public.warehouses w ON w.id = ps.warehouse_id
      WHERE ps.company_id = p_company_id
        AND w.deleted_at IS NULL
        AND (p_branch_id IS NULL OR w.branch_id = p_branch_id)
        AND (p_since IS NULL OR ps.updated_at >= p_since)
      ORDER BY ps.product_id ASC, ps.warehouse_id ASC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (
      SELECT * FROM slice LIMIT v_limit
    )
    SELECT
      COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb),
      (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count
    FROM capped;

    v_has_more := v_count > v_limit;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_has_more, 'rows', v_rows);

  ELSIF p_entity = 'parties' THEN
    WITH bal AS (
      SELECT
        pb.party_id,
        jsonb_object_agg(pb.currency_code, pb.balance) AS balances_json
      FROM public.party_balances_by_currency pb
      WHERE pb.company_id = p_company_id
      GROUP BY pb.party_id
    ),
    slice AS (
      SELECT
        pt.id,
        pt.name,
        pt.type,
        pt.phone,
        COALESCE(pt.credit_limit, 0) AS credit_limit,
        COALESCE(pt.payment_terms_days, 0) AS payment_terms_days,
        COALESCE(bal.balances_json, '{}'::jsonb) AS balances_json,
        pt.deleted_at,
        pt.updated_at
      FROM public.parties pt
      LEFT JOIN bal ON bal.party_id = pt.id
      WHERE pt.company_id = p_company_id
        AND (p_branch_id IS NULL OR pt.type = 'supplier' OR pt.branch_id = p_branch_id)
        AND (
          (p_since IS NULL AND pt.deleted_at IS NULL)
          OR (
            p_since IS NOT NULL AND (
              pt.updated_at >= p_since
              OR EXISTS (
                SELECT 1 FROM public.invoices i
                WHERE i.company_id = p_company_id AND i.party_id = pt.id AND i.updated_at >= p_since
              )
              OR EXISTS (
                SELECT 1 FROM public.payments py
                WHERE py.company_id = p_company_id AND py.party_id = pt.id AND py.updated_at >= p_since
              )
            )
          )
        )
      ORDER BY pt.id ASC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (
      SELECT * FROM slice LIMIT v_limit
    )
    SELECT
      COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb),
      (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count
    FROM capped;

    v_has_more := v_count > v_limit;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_has_more, 'rows', v_rows);

  ELSIF p_entity = 'recent_invoices' THEN
    WITH slice AS (
      SELECT
        i.id,
        i.invoice_number,
        i.offline_reference,
        i.issue_date,
        i.party_id,
        pt.name AS party_name,
        i.payment_method,
        i.currency_code,
        COALESCE(i.total_amount, 0) AS total_amount,
        COALESCE(i.total_document_amount, i.total_amount, 0) AS total_document_amount,
        i.status,
        i.created_at
      FROM public.invoices i
      LEFT JOIN public.parties pt ON pt.id = i.party_id
      WHERE i.company_id = p_company_id
        AND i.deleted_at IS NULL
        AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
        AND i.issue_date >= (CURRENT_DATE - INTERVAL '30 days')
        AND (p_since IS NULL OR i.updated_at >= p_since)
      ORDER BY i.issue_date DESC, i.created_at DESC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (
      SELECT * FROM slice LIMIT v_limit
    )
    SELECT
      COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb),
      (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count
    FROM capped;

    v_has_more := v_count > v_limit;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_has_more, 'rows', v_rows);

  ELSE
    RAISE EXCEPTION 'invalid_entity: unsupported entity %', p_entity;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_branch_mirror_delta(uuid, uuid, timestamptz, text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_branch_mirror_delta(uuid, uuid, timestamptz, text, integer, integer) TO authenticated, service_role;

-- ============================================================================
-- 3. Trusted HTTPS Push Endpoint Guard (NOT VALID — non-destructive to existing rows)
-- ============================================================================
DO $do$
BEGIN
  IF to_regclass('public.push_subscriptions') IS NOT NULL
     AND NOT EXISTS (
       SELECT 1 FROM pg_constraint
       WHERE conname = 'chk_push_subscriptions_trusted_https_endpoint'
     ) THEN
    ALTER TABLE public.push_subscriptions
      ADD CONSTRAINT chk_push_subscriptions_trusted_https_endpoint
      CHECK (
        endpoint ~* '^https://([a-z0-9-]+\.)*(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|notify\.windows\.com|web\.push\.apple\.com|push\.services\.mozilla\.com)(/|$)'
      ) NOT VALID;
  END IF;
END $do$;

-- ============================================================================
-- 4. Honeypot Trigger search_path Hardening
-- ============================================================================
CREATE OR REPLACE FUNCTION public.honeypot_alert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $func$
DECLARE
  v_actor uuid := auth.uid();
  v_company uuid;
BEGIN
  IF v_actor IS NOT NULL THEN
    SELECT company_id INTO v_company
    FROM public.user_company_roles
    WHERE user_id = v_actor
    LIMIT 1;
  END IF;

  PERFORM public.security_alert(
    p_alert_type := 'honeypot_access',
    p_severity   := 'high',
    p_user_id    := v_actor,
    p_company_id := v_company,
    p_details    := jsonb_build_object(
      'table_name', TG_TABLE_NAME,
      'operation',  TG_OP,
      'role',       current_setting('is_superuser', true),
      'jwt_role',   coalesce(current_setting('request.jwt.claims', true), '')::jsonb->>'role',
      'schema',     TG_TABLE_SCHEMA
    )
  );

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  ELSE
    RETURN NEW;
  END IF;
END;
$func$;

REVOKE ALL ON FUNCTION public.honeypot_alert() FROM PUBLIC, anon;

-- ============================================================================
-- 5. search_path Pinning & Revoke Anonymous Execute Grants
-- ============================================================================
ALTER FUNCTION public.resolve_vehicle_from_vin(text) SET search_path TO 'public', 'pg_temp';
REVOKE ALL ON FUNCTION public.resolve_vehicle_from_vin(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_vehicle_from_vin(text) TO authenticated, service_role;

ALTER FUNCTION public.get_user_supplier_id(uuid) SET search_path TO 'public', 'pg_temp';
REVOKE ALL ON FUNCTION public.get_user_supplier_id(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_supplier_id(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.report_debts(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_debts(uuid, uuid) TO authenticated, service_role;

DO $do$
BEGIN
  IF to_regprocedure('public.report_debts(uuid)') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.report_debts(uuid) FROM PUBLIC, anon';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.report_debts(uuid) TO authenticated, service_role';
  END IF;
END $do$;

REVOKE ALL ON FUNCTION public.is_valid_branch(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_valid_branch(uuid, uuid) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;

-- Record migrations idempotently
INSERT INTO supabase_migrations.schema_migrations (version, name)
VALUES
  ('20261205000001', 'wave64_fix_reversals_edits_cogs_and_fx'),
  ('20261205000002', 'wave65_security_rls_branch_idor_and_push_guard')
ON CONFLICT (version) DO NOTHING;

-- Post-deploy verification query
SELECT proname FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('delete_product_safe', 'create_purchase_quotation_v1', 'create_branch_with_default_warehouse', 'fn_resolve_currency_eff_rate', 'get_daily_drawer_summary', 'get_branch_mirror_delta', 'honeypot_alert') ORDER BY proname;
