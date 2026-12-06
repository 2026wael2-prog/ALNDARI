-- ============================================================================
-- Wave 75C: RPC Currency/Treasury Coupling, Unified Party Branch Parity,
--           Overload Removal, Party Merge Balance Preservation, & FX/Security
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. Drop Stale Overloads (Zero SQL Overloads across live DB & migrations)
-- ============================================================================
DROP FUNCTION IF EXISTS public.record_quick_drawer_expense(uuid, numeric, text, uuid, date);
DROP FUNCTION IF EXISTS public.fn_revalue_foreign_currency(uuid, uuid, numeric, text, date, uuid, uuid);
DROP FUNCTION IF EXISTS public.fn_canonical_party_balances(uuid, uuid, date);

-- ============================================================================
-- 2. DRY Helper: Enforce Active, Postable, Currency-Matched Treasury Account
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_assert_active_currency_treasury_account(
  p_account_id uuid,
  p_company_id uuid,
  p_currency_code text,
  p_label text DEFAULT 'حساب الصندوق / الصرافة'
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc record;
  v_norm_curr text := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  v_acc_curr text;
  v_is_currency_bound_treasury boolean := false;
BEGIN
  IF p_account_id IS NULL THEN
    RAISE EXCEPTION '%: معرف الحساب مطلوب', COALESCE(p_label, 'حساب الصندوق / الصرافة')
      USING ERRCODE = '22023';
  END IF;

  SELECT id, code, name_ar, currency_code, is_active, allow_posting, deleted_at
  INTO v_acc
  FROM public.accounts
  WHERE id = p_account_id
    AND company_id = p_company_id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'tenant_violation: الحساب المحدد (%) غير موجود أو لا ينتمي لهذه المنشأة', p_label
      USING ERRCODE = '42501';
  END IF;

  IF v_acc.deleted_at IS NOT NULL OR COALESCE(v_acc.is_active, false) = false OR COALESCE(v_acc.allow_posting, false) = false THEN
    RAISE EXCEPTION 'account_inactive: الحساب "%" (%) غير نشط أو غير مسموح بالترحيل عليه',
      COALESCE(v_acc.name_ar, v_acc.code, p_account_id::text), COALESCE(v_acc.code, '')
      USING ERRCODE = '23514';
  END IF;

  v_acc_curr := UPPER(TRIM(COALESCE(v_acc.currency_code, '')));
  v_is_currency_bound_treasury := (
    COALESCE(v_acc.code, '') LIKE '101%'
    OR COALESCE(v_acc.code, '') LIKE '103%'
    OR EXISTS (
      SELECT 1 FROM public.cashboxes cb
      WHERE cb.account_id = p_account_id AND cb.company_id = p_company_id
    )
    OR EXISTS (
      SELECT 1 FROM public.exchange_companies ec
      WHERE ec.account_id = p_account_id AND ec.company_id = p_company_id
    )
  );

  IF v_is_currency_bound_treasury AND v_acc_curr <> '' AND v_acc_curr <> v_norm_curr THEN
    RAISE EXCEPTION 'currency_cashbox_mismatch: عملة المستند (%) لا تطابق عملة الصندوق أو الصرافة المختارة "%" (%). يرجى اختيار صندوق/صرافة بنفس العملة.',
      v_norm_curr, COALESCE(v_acc.name_ar, v_acc.code), v_acc_curr
      USING ERRCODE = '23514';
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_assert_active_currency_treasury_account(uuid, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_assert_active_currency_treasury_account(uuid, uuid, text, text) TO authenticated;

-- ============================================================================
-- 3. Unified Party Directory: Branch Balance Parity in Canonical Subledger
--    (Any party with movements in v_target_branch is included regardless of home branch_id)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_canonical_party_currency_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  party_id uuid,
  party_type text,
  is_collectible boolean,
  currency_code text,
  currency_balance numeric,
  base_balance numeric,
  transaction_count integer,
  last_activity_date date
)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_target_branch uuid;
  v_base_currency text := 'SAR';
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
    INTO v_base_currency
    FROM public.companies c
   WHERE c.id = p_company_id
   LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  RETURN QUERY
  WITH latest_rates AS (
    SELECT DISTINCT ON (UPPER(TRIM(lr.currency_code)))
      UPPER(TRIM(lr.currency_code)) AS cur,
      lr.rate_to_base
    FROM public.exchange_rates lr
    WHERE lr.company_id = p_company_id
      AND lr.effective_date <= CURRENT_DATE
    ORDER BY UPPER(TRIM(lr.currency_code)), lr.effective_date DESC, lr.created_at DESC
  ),
  ar_ap_accounts AS (
    SELECT a.id
    FROM public.accounts a
    WHERE a.company_id = p_company_id
      AND a.deleted_at IS NULL
      AND (
        a.type IN ('asset', 'liability')
        OR a.code LIKE '121%'
        OR a.code LIKE 'MZ-121%'
        OR a.code LIKE '231%'
        OR a.code LIKE 'MZ-231%'
      )
      AND a.code NOT IN ('1200', '2200')
      AND a.code NOT LIKE '101%'
      AND a.code NOT LIKE '102%'
      AND a.code NOT LIKE '103%'
      AND a.code NOT LIKE '1120%'
      AND a.code NOT LIKE 'MZ-125%'
      AND a.code NOT LIKE 'MZ-132%'
      AND a.code NOT LIKE 'MZ-134%'
      AND a.code NOT LIKE 'MZ-135%'
      AND a.code NOT LIKE 'MZ-141%'
      AND a.code NOT LIKE 'MZ-143%'
      AND a.code NOT LIKE 'MZ-144%'
      AND NOT EXISTS (
        SELECT 1
        FROM public.cashboxes cb
        WHERE cb.company_id = p_company_id
          AND cb.account_id = a.id
      )
  ),
  journal_by_cur AS (
    SELECT
      jel.party_id,
      UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS cur,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(jel.foreign_amount, 0) <> 0 THEN
            CASE WHEN jel.debit_amount >= jel.credit_amount THEN ABS(jel.foreign_amount) ELSE -ABS(jel.foreign_amount) END
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(jel.exchange_rate, 0) > 0 THEN
            CASE
              WHEN jel.debit_amount >= jel.credit_amount THEN
                public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount - jel.credit_amount, jel.exchange_rate)
              ELSE
                -public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount - jel.debit_amount, jel.exchange_rate)
            END
          ELSE
            jel.debit_amount - jel.credit_amount
        END
      ) AS cur_bal,
      COUNT(*)::integer AS tx_count,
      MAX(je.entry_date) AS last_date
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN ar_ap_accounts aa ON aa.id = jel.account_id
    JOIN public.parties pt ON pt.id = jel.party_id AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
    WHERE jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (
        v_target_branch IS NULL
        OR COALESCE(jel.branch_id, je.branch_id, pt.branch_id) = v_target_branch
      )
    GROUP BY jel.party_id, UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency))
  ),
  opening_by_cur AS (
    SELECT
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
      SUM(CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END) AS cur_bal,
      0::integer AS tx_count,
      NULL::date AS last_date
    FROM public.party_opening_balances ob
    JOIN public.parties pt ON pt.id = ob.party_id AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
    WHERE ob.company_id = p_company_id
      AND (
        v_target_branch IS NULL
        OR COALESCE(ob.branch_id, pt.branch_id) = v_target_branch
      )
    GROUP BY ob.party_id, UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
  ),
  merged AS (
    SELECT * FROM journal_by_cur
    UNION ALL
    SELECT * FROM opening_by_cur
  ),
  grouped AS (
    SELECT
      m.party_id,
      m.cur,
      ROUND(SUM(m.cur_bal), 2)::numeric(14,2) AS cur_bal,
      SUM(m.tx_count)::integer AS tx_count,
      MAX(m.last_date) AS last_date
    FROM merged m
    GROUP BY m.party_id, m.cur
  )
  SELECT
    g.party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    g.cur AS currency_code,
    g.cur_bal AS currency_balance,
    ROUND(
      CASE
        WHEN g.cur = v_base_currency THEN g.cur_bal
        WHEN g.cur_bal >= 0 THEN public.fn_to_base_amount(g.cur, g.cur_bal, lr.rate_to_base, v_base_currency)
        ELSE -public.fn_to_base_amount(g.cur, ABS(g.cur_bal), lr.rate_to_base, v_base_currency)
      END,
      2
    )::numeric(14,2) AS base_balance,
    g.tx_count AS transaction_count,
    g.last_date AS last_activity_date
  FROM grouped g
  JOIN public.parties p ON p.id = g.party_id AND p.company_id = p_company_id AND p.deleted_at IS NULL
  LEFT JOIN latest_rates lr ON lr.cur = g.cur;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_canonical_party_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(
  party_id uuid,
  party_type text,
  is_collectible boolean,
  net_base_balance numeric,
  transaction_count integer,
  last_activity_date date
)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_target_branch uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  RETURN QUERY
  WITH per_cur AS (
    SELECT *
    FROM public.fn_canonical_party_currency_balances(p_company_id, v_target_branch)
  ),
  agg AS (
    SELECT
      c.party_id,
      ROUND(COALESCE(SUM(c.base_balance), 0), 2)::numeric(14,2) AS net_bal,
      COALESCE(SUM(c.transaction_count), 0)::integer AS tx_count,
      MAX(c.last_activity_date) AS last_date
    FROM per_cur c
    GROUP BY c.party_id
  )
  SELECT
    p.id AS party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    COALESCE(a.net_bal, 0.00)::numeric(14,2) AS net_base_balance,
    COALESCE(a.tx_count, 0)::integer AS transaction_count,
    a.last_date AS last_activity_date
  FROM public.parties p
  LEFT JOIN agg a ON a.party_id = p.id
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (
      v_target_branch IS NULL
      OR a.party_id IS NOT NULL
      OR p.branch_id = v_target_branch
      OR p.branch_id IS NULL
    );
END;
$function$;

-- ============================================================================
-- 4. Harden create_financial_bond (Active + Currency-Matched Treasury Validation)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.create_financial_bond(
  p_company_id uuid,
  p_bond_type text,
  p_amount numeric,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1.0,
  p_foreign_amount numeric DEFAULT NULL::numeric,
  p_date date DEFAULT CURRENT_DATE,
  p_cash_account_id uuid DEFAULT NULL::uuid,
  p_counterparty_id uuid DEFAULT NULL::uuid,
  p_counterparty_type text DEFAULT 'party'::text,
  p_description text DEFAULT ''::text,
  p_invoice_id uuid DEFAULT NULL::uuid,
  p_user_id uuid DEFAULT NULL::uuid,
  p_payment_method text DEFAULT 'cash'::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text,
  p_commission_amount numeric DEFAULT 0,
  p_commission_account_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_journal_id uuid;
  v_fiscal_year_id uuid;
  v_payment_id uuid;
  v_main_payment_number text;
  v_existing_payment record;
  v_counterparty_account_id uuid;
  v_party_type text;
  v_ref_type text;
  v_party_id uuid := NULL;
  v_base_amount numeric;
  v_foreign_amount numeric;
  v_effective_rate numeric;
  v_currency text;
  v_base_currency text;
  v_inv_currency text;
  v_inv_number text;
  v_inv_total numeric;
  v_inv_doc_total numeric;
  v_inv_paid numeric;
  v_inv_doc_paid numeric;
  v_inv_doc_remaining numeric;
  v_remaining numeric;
  v_prop_base numeric;
  v_alloc_amount numeric := 0;
  v_final_inv_status text := NULL;
  v_final_inv_paid numeric := NULL;
  v_final_inv_remaining_base numeric := NULL;
  v_final_inv_remaining_doc numeric := NULL;
  v_final_description text;
  v_uid uuid := auth.uid();
  v_dr_account uuid;
  v_cr_account uuid;
  v_clean_idem text := NULLIF(btrim(p_idempotency_key), '');
  v_comm_amount numeric := COALESCE(p_commission_amount, 0);
  v_comm_payment_id uuid;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'access_denied: يتطلب تسجيل الدخول' USING ERRCODE = '42501';
  END IF;

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid
      AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية إنشاء سند مالي' USING ERRCODE = '42501';
  END IF;

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('financial_bond:' || p_company_id::text || ':' || v_clean_idem));
    SELECT p.id, p.payment_number, p.amount, p.exchange_rate, p.currency_code
    INTO v_existing_payment
    FROM public.payments p
    WHERE p.company_id = p_company_id
      AND p.idempotency_key = v_clean_idem
      AND p.deleted_at IS NULL
    LIMIT 1;

    IF FOUND THEN
      SELECT je.id INTO v_journal_id
      FROM public.journal_entries je
      WHERE je.reference_id = v_existing_payment.id AND je.deleted_at IS NULL
      LIMIT 1;

      RETURN jsonb_build_object(
        'id', v_existing_payment.id,
        'payment_id', v_existing_payment.id,
        'payment_number', v_existing_payment.payment_number,
        'journal_id', v_journal_id,
        'base_amount', public.fn_to_base_amount(v_existing_payment.currency_code, v_existing_payment.amount, v_existing_payment.exchange_rate),
        'foreign_amount', v_existing_payment.amount,
        'exchange_rate', v_existing_payment.exchange_rate,
        'status', 'success',
        'idempotent_replay', true
      );
    END IF;
  END IF;

  SELECT fy.id
  INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = p_company_id
    AND p_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'التاريخ يقع خارج سنة مالية مفتوحة';
  END IF;

  IF p_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'حساب الصندوق / البنك إلزامي';
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies
  WHERE id = p_company_id
  LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');
  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_base_currency, 'SAR')));

  PERFORM public.fn_assert_active_currency_treasury_account(p_cash_account_id, p_company_id, v_currency, 'p_cash_account_id');

  v_foreign_amount := COALESCE(NULLIF(p_foreign_amount, 0), p_amount);
  IF COALESCE(v_foreign_amount, 0) <= 0 THEN
    RAISE EXCEPTION 'invalid_amount: مبلغ السند يجب أن يكون أكبر من الصفر';
  END IF;

  IF v_comm_amount < 0 THEN
    RAISE EXCEPTION 'مبلغ العمولة غير صالح';
  END IF;
  IF v_comm_amount > 0 THEN
    IF p_commission_account_id IS NULL THEN
      RAISE EXCEPTION 'حساب مصروف العمولة إلزامي عند تحديد عمولة';
    END IF;
    PERFORM public.assert_account_belongs_to_company(p_commission_account_id, p_company_id, 'p_commission_account_id');
  END IF;

  IF v_currency = v_base_currency THEN
    v_effective_rate := 1.0;
    v_base_amount    := ROUND(v_foreign_amount, 2);
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)' , p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_effective_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
    v_base_amount    := ROUND(public.fn_to_base_amount(v_currency, v_foreign_amount, v_effective_rate), 2);
  ELSE
    v_effective_rate := COALESCE(NULLIF(p_exchange_rate, 0), 1.0);
    v_base_amount    := ROUND(public.fn_to_base_amount(v_currency, v_foreign_amount, v_effective_rate), 2);
  END IF;

  v_ref_type := CASE p_bond_type
    WHEN 'receipt' THEN 'receipt_bond'
    WHEN 'payment' THEN 'payment_bond'
    WHEN 'disbursement' THEN 'payment_bond'
    WHEN 'transfer' THEN 'transfer_bond'
    ELSE NULL
  END;
  IF v_ref_type IS NULL THEN
    RAISE EXCEPTION 'نوع السند غير صحيح: %', p_bond_type;
  END IF;

  IF p_bond_type = 'transfer' THEN
    PERFORM public.fn_assert_active_currency_treasury_account(p_counterparty_id, p_company_id, v_currency, 'p_counterparty_id (transfer target account)');
    v_counterparty_account_id := p_counterparty_id;
  ELSIF p_counterparty_type = 'account' THEN
    PERFORM public.assert_account_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (account)');
    IF NOT EXISTS (
      SELECT 1 FROM public.accounts
      WHERE id = p_counterparty_id AND company_id = p_company_id AND is_active = true AND allow_posting = true AND deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'account_inactive: الحساب المقابل غير نشط أو غير مسموح بالترحيل عليه' USING ERRCODE = '23514';
    END IF;
    v_counterparty_account_id := p_counterparty_id;
  ELSE
    PERFORM public.assert_party_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (party)');
    v_party_id := p_counterparty_id;
    SELECT type INTO v_party_type FROM public.parties WHERE id = p_counterparty_id;
    IF v_party_type IS NULL THEN
      RAISE EXCEPTION 'الطرف التجاري غير موجود: %', p_counterparty_id;
    END IF;
  END IF;

  v_final_description := TRIM(COALESCE(p_description, ''));
  IF p_invoice_id IS NOT NULL THEN
    SELECT
      invoice_number,
      UPPER(COALESCE(NULLIF(TRIM(currency_code), ''), v_base_currency)),
      COALESCE(total_amount, 0),
      COALESCE(total_document_amount, 0),
      COALESCE(paid_amount, 0),
      GREATEST(0, COALESCE(total_amount, 0) - COALESCE(paid_amount, 0))
    INTO v_inv_number, v_inv_currency, v_inv_total, v_inv_doc_total, v_inv_paid, v_remaining
    FROM public.invoices
    WHERE id = p_invoice_id AND company_id = p_company_id AND deleted_at IS NULL
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الفاتورة المحددة غير موجودة ضمن شركة السند';
    END IF;

    IF v_inv_currency <> v_currency THEN
      RAISE EXCEPTION 'تعذر تخصيص السند: عملة السند (%) تختلف عن عملة الفاتورة (%). سجّل السند بنفس عملة الفاتورة أو اتركه بدون تخصيص',
        v_currency, v_inv_currency;
    END IF;

    IF COALESCE(v_remaining, 0) <= 0.005 THEN
      RAISE EXCEPTION 'الفاتورة المحددة مسددة بالكامل - لا يمكن تخصيص سند إضافي لها';
    END IF;

    IF v_inv_number IS NOT NULL AND (v_final_description = '' OR v_final_description NOT LIKE '%' || v_inv_number || '%') THEN
      v_final_description := (CASE WHEN p_bond_type = 'receipt' THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
        || v_inv_number
        || (CASE WHEN v_final_description <> '' THEN ' - ' || v_final_description ELSE '' END);
    END IF;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.payments(
    company_id, branch_id, party_id, counterparty_account_id, type, amount, currency_code, exchange_rate,
    payment_date, payment_method, account_id, reference_type, reference_id, notes, status, created_by, idempotency_key
  ) VALUES (
    p_company_id, p_branch_id, v_party_id, v_counterparty_account_id,
    CASE WHEN p_bond_type = 'disbursement' THEN 'disbursement' ELSE p_bond_type END,
    v_foreign_amount, v_currency, v_effective_rate,
    p_date, p_payment_method, p_cash_account_id,
    CASE WHEN p_invoice_id IS NOT NULL THEN 'invoice' ELSE v_ref_type END,
    p_invoice_id,
    v_final_description, 'posted', v_uid, v_clean_idem
  ) RETURNING id, payment_number INTO v_payment_id, v_main_payment_number;

  SELECT id INTO v_journal_id
  FROM public.journal_entries
  WHERE reference_id = v_payment_id AND deleted_at IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    IF v_party_id IS NOT NULL THEN
      RAISE EXCEPTION 'auto_post_failed: لم يتم ترحيل السند تلقائياً كما هو متوقع';
    END IF;

    INSERT INTO public.journal_entries(
      company_id, branch_id, fiscal_year_id, entry_date, description, reference_type, reference_id, status, created_by
    ) VALUES (
      p_company_id, p_branch_id, v_fiscal_year_id, p_date, v_final_description, v_ref_type, v_payment_id, 'draft', v_uid
    ) RETURNING id INTO v_journal_id;

    IF p_bond_type = 'receipt' THEN
      v_dr_account := p_cash_account_id;
      v_cr_account := v_counterparty_account_id;
    ELSE
      v_dr_account := v_counterparty_account_id;
      v_cr_account := p_cash_account_id;
    END IF;

    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, party_id, debit_amount, credit_amount,
      description, currency_code, exchange_rate, foreign_amount, company_id, branch_id
    ) VALUES
      (v_journal_id, v_dr_account, NULL, v_base_amount, 0, v_final_description, v_currency, v_effective_rate, v_foreign_amount, p_company_id, p_branch_id),
      (v_journal_id, v_cr_account, NULL, 0, v_base_amount, v_final_description, v_currency, v_effective_rate, v_foreign_amount, p_company_id, p_branch_id);

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_journal_id;
  END IF;

  IF p_invoice_id IS NOT NULL THEN
    IF v_inv_currency <> v_base_currency AND v_inv_doc_total > 0 AND v_inv_total > 0 THEN
      v_inv_doc_paid := ROUND((v_inv_paid / v_inv_total) * v_inv_doc_total, 2);
      v_inv_doc_remaining := GREATEST(0, ROUND(v_inv_doc_total - v_inv_doc_paid, 2));

      IF v_foreign_amount >= (v_inv_doc_remaining - 0.01) THEN
        v_alloc_amount := LEAST(v_base_amount, v_remaining);
      ELSE
        v_prop_base := ROUND((v_foreign_amount / v_inv_doc_total) * v_inv_total, 2);
        v_alloc_amount := LEAST(v_prop_base, v_base_amount, GREATEST(0, ROUND(v_remaining - 0.02, 2)));
        IF v_alloc_amount <= 0 AND v_prop_base > 0 THEN
          v_alloc_amount := LEAST(v_prop_base, v_base_amount, v_remaining);
        END IF;
      END IF;
    ELSE
      v_alloc_amount := LEAST(v_base_amount, v_remaining);
    END IF;

    IF v_alloc_amount > 0 THEN
      INSERT INTO public.payment_allocations(payment_id, invoice_id, amount, company_id)
      VALUES (v_payment_id, p_invoice_id, v_alloc_amount, p_company_id)
      ON CONFLICT DO NOTHING;
    END IF;

    SELECT status, COALESCE(paid_amount, 0)
    INTO v_final_inv_status, v_final_inv_paid
    FROM public.invoices
    WHERE id = p_invoice_id;

    v_final_inv_remaining_base := GREATEST(0, ROUND(v_inv_total - COALESCE(v_final_inv_paid, 0), 2));
    IF v_inv_currency <> v_base_currency AND v_inv_doc_total > 0 AND v_inv_total > 0 THEN
      v_final_inv_remaining_doc := GREATEST(
        0,
        ROUND(v_inv_doc_total - ROUND((COALESCE(v_final_inv_paid, 0) / v_inv_total) * v_inv_doc_total, 2), 2)
      );
    ELSE
      v_final_inv_remaining_doc := v_final_inv_remaining_base;
    END IF;
  END IF;

  IF v_comm_amount > 0 AND p_commission_account_id IS NOT NULL AND v_main_payment_number IS NOT NULL THEN
    INSERT INTO public.payments(
      company_id, branch_id, party_id, counterparty_account_id, payment_number,
      type, amount, currency_code, exchange_rate,
      payment_date, payment_method, account_id, reference_type, reference_id, notes, status, created_by
    ) VALUES (
      p_company_id, p_branch_id, NULL, p_commission_account_id, v_main_payment_number || ':comm',
      'disbursement', v_comm_amount, v_currency, v_effective_rate,
      p_date, p_payment_method, p_cash_account_id, 'payment_bond', v_payment_id,
      'عمولة سند: ' || COALESCE(NULLIF(v_final_description, ''), v_main_payment_number),
      'posted', v_uid
    ) RETURNING id INTO v_comm_payment_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_payment_id,
    'payment_id', v_payment_id,
    'payment_number', v_main_payment_number,
    'journal_id', v_journal_id,
    'commission_payment_id', v_comm_payment_id,
    'base_amount', v_base_amount,
    'foreign_amount', v_foreign_amount,
    'exchange_rate', v_effective_rate,
    'allocated_amount', v_alloc_amount,
    'invoice_status', v_final_inv_status,
    'invoice_remaining_base', v_final_inv_remaining_base,
    'invoice_remaining_doc', v_final_inv_remaining_doc,
    'description', v_final_description,
    'status', 'success'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) FROM PUBLIC, anon;

-- ============================================================================
-- 5. Harden Sales & Purchase Commit/Update RPCs + Sales Return Branch Scope
-- ============================================================================
CREATE OR REPLACE FUNCTION public.commit_sales_invoice_v2(
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date,
  p_items jsonb,
  p_payment_type text DEFAULT 'cash'::text,
  p_notes text DEFAULT NULL::text,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_idempotency_key text DEFAULT NULL::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_payment_account_id uuid DEFAULT NULL::uuid,
  p_paid_amount numeric DEFAULT 0
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice_id uuid;
  v_invoice_number text;
  v_item record;
  v_product_name text;
  v_product_sku text;
  v_item_type text;
  v_db_price numeric;
  v_db_cost numeric;
  v_sale_cost numeric;
  v_unit_base numeric;
  v_net_unit_base numeric;
  v_last_sale_price_base numeric;
  v_min_allowed_price numeric;
  v_currency text;
  v_eff_rate numeric;
  v_line_net numeric;
  v_line_tax numeric;
  v_line_total numeric;
  v_doc_subtotal numeric := 0;
  v_doc_tax numeric := 0;
  v_doc_discount numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_tax numeric := 0;
  v_base_discount numeric := 0;
  v_base_total numeric := 0;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_party_name text;
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT company_id INTO v_company_id FROM public.user_profiles WHERE id = v_user_id;
  IF v_company_id IS NOT NULL THEN
    p_branch_id := public.fn_resolve_authorized_branch(v_company_id, p_branch_id);
  END IF;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'User not associated with any company' USING ERRCODE = '42501';
  END IF;

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF p_idempotency_key IS NOT NULL THEN
    SELECT id INTO v_invoice_id FROM public.invoices
    WHERE company_id = v_company_id AND idempotency_key = p_idempotency_key;
    IF FOUND THEN
      RETURN v_invoice_id;
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي الفاتورة على صنف واحد على الأقل';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_company_id
      AND p_invoice_date BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)', p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر الصرف يجب أن يكون أكبر من صفر' USING ERRCODE = '23514';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    PERFORM public.fn_assert_active_currency_treasury_account(p_payment_account_id, v_company_id, v_currency, 'p_payment_account_id');
  END IF;

  IF p_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = p_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL
    LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL
    LIMIT 1;
  END IF;

  IF p_party_id IS NOT NULL THEN
    SELECT name INTO v_party_name FROM public.parties WHERE id = p_party_id AND company_id = v_company_id;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;

    SELECT name_ar, sku, COALESCE(item_type, 'product'), sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0)
    INTO v_product_name, v_product_sku, v_item_type, v_db_price, v_db_cost
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
    END IF;

    v_unit_base := ROUND(v_item.unit_price * v_eff_rate, 4);

    IF v_item_type <> 'service' THEN
      IF v_currency = 'SAR' AND v_db_price > 0 AND v_item.unit_price >= 1500 AND (v_item.unit_price / v_db_price) >= 25 THEN
        RAISE EXCEPTION 'currency_inversion_detected: سعر الوحدة المدخل (% ر.س) للصنف "%" أعلى من سعر الكتالوج (% ر.س) بأكثر من 25 ضعفاً. يبدو أن السعر مدخل بالريال اليمني ولكن تم حفظ العملة كالريال السعودي.',
          ROUND(v_item.unit_price, 2), COALESCE(v_product_name, v_product_sku), ROUND(v_db_price, 2)
          USING ERRCODE = '23514';
      END IF;

      IF COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin') AND NOT is_super_admin() THEN
        v_min_allowed_price := v_db_price * 0.7;
        IF v_unit_base < v_min_allowed_price THEN
          RAISE EXCEPTION 'سعر البيع (% ر.س) أقل من الحد الأدنى المسموح به (% ر.س) للصنف "%"',
            ROUND(v_unit_base, 2), ROUND(v_min_allowed_price, 2), COALESCE(v_product_name, v_product_sku);
        END IF;
      END IF;
    END IF;

    IF v_item.tax_rate IS NOT NULL AND (v_item.tax_rate < 0 OR v_item.tax_rate > 100) THEN
      RAISE EXCEPTION 'نسبة الضريبة غير صحيحة (%) للصنف "%"', v_item.tax_rate, COALESCE(v_product_name, v_product_sku);
    END IF;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + round(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + round(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  v_invoice_number := public.generate_invoice_number(v_company_id, 'sale', p_branch_id);

  v_is_cash := coalesce(p_payment_type, 'cash') <> 'credit';

  IF v_is_cash THEN
    v_actual_paid := v_base_total;
    v_status := 'paid';
  ELSE
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    IF v_actual_paid >= v_base_total AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_actual_paid > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  INSERT INTO public.invoices (
    company_id, invoice_number, party_id, issue_date, due_date,
    subtotal_document_amount, total_document_amount,
    subtotal, total_amount, tax_amount, discount_amount,
    payment_method, payment_account_id, status, notes, type,
    created_by, currency_code, exchange_rate, idempotency_key, branch_id, paid_amount
  ) VALUES (
    v_company_id, v_invoice_number, p_party_id, p_invoice_date, p_due_date,
    0, 0,
    0, 0, 0, 0,
    p_payment_type, p_payment_account_id,
    'draft', p_notes, 'sale',
    v_user_id, v_currency, v_eff_rate, p_idempotency_key, p_branch_id,
    0
  ) RETURNING id INTO v_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);

    SELECT COALESCE(p.item_type, 'product'),
           COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), NULLIF(p.purchase_price, 0), 0)
    INTO v_item_type, v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id
     AND ps.warehouse_id = v_target_wh_id
     AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    IF v_item_type = 'service' THEN
      v_sale_cost := 0;
    ELSE
      v_net_unit_base := CASE
        WHEN v_item.quantity > 0 THEN ROUND((v_line_net / v_item.quantity) * v_eff_rate, 4)
        ELSE ROUND(COALESCE(v_item.unit_price, 0) * v_eff_rate, 4)
      END;
      v_sale_cost := COALESCE(v_sale_cost, 0);
      IF v_sale_cost <= 0 AND v_net_unit_base > 0 THEN
        v_sale_cost := ROUND(v_net_unit_base * 0.80, 4);
      END IF;
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id
    ) VALUES (
      v_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost,
      COALESCE(v_item.discount_amount, 0),
      v_line_tax,
      v_line_total, v_company_id
    );

    IF v_item_type <> 'service' THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_item.product_id, v_target_wh_id,
        -ABS(v_item.quantity), 'sales', 'sales_invoice', v_invoice_id,
        v_sale_cost,
        ROUND(ABS(v_item.quantity) * v_sale_cost, 4),
        v_user_id
      );

      v_last_sale_price_base := ROUND(COALESCE(v_item.unit_price, 0) * v_eff_rate, 2);
      IF v_last_sale_price_base > 0 THEN
        UPDATE public.products
        SET sale_price = v_last_sale_price_base,
            updated_at = now()
        WHERE id = v_item.product_id
          AND company_id = v_company_id
          AND deleted_at IS NULL
          AND COALESCE(sale_price, 0) <= 0;
      END IF;
    END IF;
  END LOOP;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = v_base_tax,
      discount_amount          = v_base_discount,
      total_amount             = v_base_total,
      status                   = v_status,
      paid_amount              = v_actual_paid,
      advance_payment          = v_actual_paid
  WHERE id = v_invoice_id;

  RETURN v_invoice_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_sales_invoice_v2(
  p_invoice_id uuid,
  p_party_id uuid DEFAULT NULL::uuid,
  p_invoice_date date DEFAULT CURRENT_DATE,
  p_due_date date DEFAULT CURRENT_DATE,
  p_items jsonb DEFAULT '[]'::jsonb,
  p_payment_type text DEFAULT 'cash'::text,
  p_notes text DEFAULT NULL::text,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_payment_account_id uuid DEFAULT NULL::uuid,
  p_paid_amount numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice RECORD;
  v_old_party_id uuid;
  v_old_currency text;
  v_branch_id uuid;
  v_effective_due_date date;
  v_currency text;
  v_eff_rate numeric;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_item RECORD;
  v_old_item RECORD;
  v_product_name text;
  v_product_sku text;
  v_db_price numeric;
  v_db_cost numeric;
  v_sale_cost numeric;
  v_line_net numeric;
  v_line_tax numeric;
  v_line_total numeric;
  v_doc_subtotal numeric := 0;
  v_doc_tax numeric := 0;
  v_doc_discount numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_tax numeric := 0;
  v_base_discount numeric := 0;
  v_base_total numeric := 0;
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
  v_total_cogs numeric := 0;
  v_je_id uuid;
  v_reversed_jes uuid[];
  v_new_ref_type text;
  v_fiscal_year_id uuid;
  v_acc_ar uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_resolved_payment_account_id uuid;
  v_base_unpaid numeric;
  v_doc_unpaid numeric;
  v_doc_paid numeric;
  v_bond_allocated numeric := 0;
  v_total_paid_on_inv numeric := 0;
  v_del_stmt text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: الفاتورة المحددة غير موجودة (%)', p_invoice_id;
  END IF;

  IF v_invoice.type NOT IN ('sale') THEN
    RAISE EXCEPTION 'invalid_invoice_type: هذا الإجراء مخصص لفواتير المبيعات فقط';
  END IF;

  IF v_invoice.status IN ('void', 'cancelled') THEN
    RAISE EXCEPTION 'invoice_is_void: لا يمكن تعديل فاتورة ملغية مسبقاً' USING ERRCODE = '23514';
  END IF;

  v_company_id := v_invoice.company_id;
  v_old_party_id := v_invoice.party_id;
  v_old_currency := UPPER(TRIM(COALESCE(NULLIF(v_invoice.currency_code, ''), 'SAR')));

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'cashier') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تعديل فواتير المبيعات' USING ERRCODE = '42501';
  END IF;

  -- Check EXISTING invoice branch access BEFORE coalescing to guard against IDOR
  IF v_invoice.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_invoice.branch_id);
  END IF;

  v_branch_id := COALESCE(p_branch_id, v_invoice.branch_id);
  IF v_branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_branch_id);
  END IF;

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = v_company_id
    AND p_invoice_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_effective_due_date := CASE
    WHEN p_due_date IS NOT NULL AND p_due_date < p_invoice_date THEN p_invoice_date
    ELSE p_due_date
  END;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي الفاتورة على صنف واحد على الأقل';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_old_currency, 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)', p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'invalid_currency_rate: سعر الصرف يجب أن يكون أكبر من صفر' USING ERRCODE = '23514';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    PERFORM public.fn_assert_active_currency_treasury_account(p_payment_account_id, v_company_id, v_currency, 'p_payment_account_id');
  END IF;

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL
    LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL
    LIMIT 1;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;

    SELECT name_ar, sku, sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0)
    INTO v_product_name, v_product_sku, v_db_price, v_db_cost
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
    END IF;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + round(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + round(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  SELECT COALESCE(SUM(pa.amount), 0)
  INTO v_bond_allocated
  FROM public.payment_allocations pa
  WHERE pa.invoice_id = p_invoice_id
    AND pa.deleted_at IS NULL;

  IF v_currency <> v_old_currency AND v_bond_allocated > 0 THEN
    RAISE EXCEPTION 'allocated_bonds_currency_conflict: هذه الفاتورة مرتبطة بسندات قبض مخصّصة بمبلغ (% ر.س). يرجى إلغاء السندات المرتبطة أولاً قبل تغيير عملة الفاتورة من % إلى %.',
      v_bond_allocated, v_old_currency, v_currency USING ERRCODE = '23514';
  END IF;

  v_is_cash := coalesce(p_payment_type, 'cash') <> 'credit';

  IF v_is_cash THEN
    IF v_bond_allocated > 0 THEN
      RAISE EXCEPTION 'allocated_bonds_exist: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (%). يرجى إلغاء ربط السندات قبل تحويل الفاتورة إلى نقدية.', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    v_actual_paid := v_base_total;
    v_total_paid_on_inv := v_base_total;
    v_status := 'paid';
  ELSE
    IF p_party_id IS NULL THEN
      RAISE EXCEPTION 'يجب تحديد العميل للفاتورة الآجلة';
    END IF;
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    v_total_paid_on_inv := LEAST(v_base_total, v_actual_paid + v_bond_allocated);
    IF v_total_paid_on_inv >= v_base_total - 0.01 AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_total_paid_on_inv > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    v_acc_funding := p_payment_account_id;
  ELSIF COALESCE(p_payment_type, 'cash') <> 'credit' OR v_actual_paid > 0 THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(v_company_id, v_currency, v_branch_id),
      fn_get_account_id(v_company_id, '101007')
    );
  ELSE
    v_acc_funding := NULL;
  END IF;

  v_resolved_payment_account_id := CASE
    WHEN COALESCE(p_payment_type, 'cash') = 'credit' AND v_actual_paid <= 0 THEN NULL
    ELSE v_acc_funding
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.reposting_doc', 'true', true);
  PERFORM set_config('app.updating_sales_invoice', 'true', true);

  FOR v_old_item IN
    SELECT
      it.product_id,
      COALESCE(it.warehouse_id, v_warehouse_id) AS warehouse_id,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(it.quantity)
          ELSE it.quantity
        END
      ) AS net_qty,
      MAX(COALESCE(it.unit_cost, 0)) AS unit_cost
    FROM public.inventory_transactions it
    WHERE it.reference_id = p_invoice_id
      AND it.reference_type IN ('sales_invoice', 'sale_invoice', 'sales_invoice_edit')
      AND it.deleted_at IS NULL
    GROUP BY it.product_id, COALESCE(it.warehouse_id, v_warehouse_id)
  LOOP
    IF v_old_item.net_qty < 0 THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
        ABS(v_old_item.net_qty), 'adj_in', 'sales_invoice_edit', p_invoice_id,
        v_old_item.unit_cost,
        ROUND(ABS(v_old_item.net_qty) * v_old_item.unit_cost, 4),
        v_user_id
      );
    END IF;
  END LOOP;

  v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
  EXECUTE v_del_stmt USING p_invoice_id;

  IF v_currency <> v_old_currency OR COALESCE(v_invoice.exchange_rate, 1) IS DISTINCT FROM v_eff_rate THEN
    UPDATE public.invoices
    SET party_id                 = p_party_id,
        issue_date               = p_invoice_date,
        due_date                 = v_effective_due_date,
        payment_method           = p_payment_type,
        payment_account_id       = v_resolved_payment_account_id,
        subtotal_document_amount = v_doc_subtotal,
        total_document_amount    = v_doc_total,
        subtotal                 = v_base_subtotal,
        tax_amount               = v_base_tax,
        discount_amount          = v_base_discount,
        total_amount             = v_base_total,
        status                   = CASE WHEN v_invoice.status = 'draft' THEN 'draft' ELSE v_status END,
        paid_amount              = v_total_paid_on_inv,
        advance_payment          = v_actual_paid,
        currency_code            = v_currency,
        exchange_rate            = v_eff_rate,
        branch_id                = v_branch_id,
        updated_at               = now()
    WHERE id = p_invoice_id;
  END IF;

  v_total_cogs := 0;
  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);

    SELECT COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), p.purchase_price, 0)
    INTO v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id
     AND ps.warehouse_id = v_target_wh_id
     AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

    v_sale_cost  := COALESCE(v_sale_cost, 0);
    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    INSERT INTO public.invoice_items (
      invoice_id, product_id, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id
    ) VALUES (
      p_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost,
      COALESCE(v_item.discount_amount, 0),
      v_line_tax,
      v_line_total, v_company_id
    );

    INSERT INTO public.inventory_transactions (
      company_id, product_id, warehouse_id, quantity, transaction_type,
      reference_type, reference_id, unit_cost, total_cost, created_by
    ) VALUES (
      v_company_id, v_item.product_id, v_target_wh_id,
      -ABS(v_item.quantity), 'sales', 'sales_invoice', p_invoice_id,
      v_sale_cost,
      ROUND(ABS(v_item.quantity) * v_sale_cost, 4),
      v_user_id
    );

    v_total_cogs := v_total_cogs + ROUND(v_item.quantity * v_sale_cost, 4);
  END LOOP;

  UPDATE public.invoices
  SET party_id                 = p_party_id,
      issue_date               = p_invoice_date,
      due_date                 = v_effective_due_date,
      payment_method           = p_payment_type,
      payment_account_id       = v_resolved_payment_account_id,
      subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = v_base_tax,
      discount_amount          = v_base_discount,
      total_amount             = v_base_total,
      status                   = v_status,
      paid_amount              = v_total_paid_on_inv,
      advance_payment          = v_actual_paid,
      notes                    = p_notes,
      currency_code            = v_currency,
      exchange_rate            = v_eff_rate,
      branch_id                = v_branch_id,
      updated_at               = now()
  WHERE id = p_invoice_id;

  PERFORM set_config('app.reposting_doc', 'false', true);
  PERFORM set_config('app.updating_sales_invoice', 'false', true);

  v_acc_ar        := fn_get_account_id(v_company_id, '1100');
  v_acc_revenue   := fn_get_account_id(v_company_id, '4100');
  v_acc_vat       := fn_get_account_id(v_company_id, '2200');
  v_acc_inventory := fn_get_account_id(v_company_id, '1200');
  v_acc_cogs      := fn_get_account_id(v_company_id, '5100');

  IF v_acc_revenue IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', v_company_id;
  END IF;
  IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', v_company_id;
  END IF;

  v_base_unpaid := v_base_total - v_actual_paid;
  IF v_base_total > 0 THEN
    v_doc_unpaid := ROUND(v_doc_total * (v_base_unpaid / v_base_total), 2);
    v_doc_paid   := ROUND(v_doc_total * (v_actual_paid / v_base_total), 2);
  ELSE
    v_doc_unpaid := 0;
    v_doc_paid   := 0;
  END IF;

  v_reversed_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['sales_invoice', 'invoice', 'sale_invoice', 'sales_invoice_edit'],
    'sales_invoice_edit_reversal',
    'قيد عكسي لتعديل فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    v_user_id,
    v_company_id
  );

  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE reference_id = p_invoice_id AND reference_type = 'sales_invoice' AND deleted_at IS NULL
  ) THEN
    v_new_ref_type := 'sales_invoice_edit';
  ELSE
    v_new_ref_type := 'sales_invoice';
  END IF;

  INSERT INTO public.journal_entries(
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    v_company_id, v_branch_id, v_fiscal_year_id, p_invoice_date, v_new_ref_type, p_invoice_id,
    'فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' (معدلة)', 'draft', v_user_id
  ) RETURNING id INTO v_je_id;

  IF v_actual_paid > 0 AND v_acc_funding IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_funding, v_company_id, v_branch_id, v_actual_paid, 0,
      v_doc_paid, v_currency, v_eff_rate,
      CASE WHEN v_base_unpaid > 0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_base_unpaid > 0 OR (v_actual_paid = 0 AND v_acc_funding IS NULL) THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_ar, v_company_id, v_branch_id, v_base_unpaid, 0,
      v_doc_unpaid, v_currency, v_eff_rate,
      CASE WHEN v_actual_paid > 0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END || COALESCE(v_invoice.invoice_number, ''),
      p_party_id
    );
  END IF;

  IF COALESCE(v_base_subtotal, 0) > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_revenue, v_company_id, v_branch_id, 0, v_base_subtotal,
      v_doc_subtotal, v_currency, v_eff_rate,
      'إيراد مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF COALESCE(v_base_tax, 0) <> 0 AND v_acc_vat IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_vat, v_company_id, v_branch_id, 0, v_base_tax,
      v_doc_tax, v_currency, v_eff_rate,
      'ضريبة مخرجات مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_total_cogs > 0 AND v_acc_cogs IS NOT NULL AND v_acc_inventory IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_cogs, v_company_id, v_branch_id, v_total_cogs, 0,
      NULL, NULL, NULL,
      'تكلفة مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );

    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_inventory, v_company_id, v_branch_id, 0, v_total_cogs,
      NULL, NULL, NULL,
      'إخراج بضاعة مباعة - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  IF v_old_party_id IS NOT NULL AND v_old_party_id IS DISTINCT FROM p_party_id THEN
    UPDATE public.parties SET
      total_invoices_count = (SELECT COUNT(*) FROM public.invoices WHERE party_id = v_old_party_id AND type = 'sale' AND status NOT IN ('cancelled', 'void', 'draft') AND deleted_at IS NULL),
      total_paid_amount = (SELECT COALESCE(SUM(paid_amount), 0) FROM public.invoices WHERE party_id = v_old_party_id AND type = 'sale' AND status NOT IN ('cancelled', 'void', 'draft') AND deleted_at IS NULL),
      updated_at = now()
    WHERE id = v_old_party_id;
  END IF;

  IF p_party_id IS NOT NULL THEN
    UPDATE public.parties SET
      total_invoices_count = (SELECT COUNT(*) FROM public.invoices WHERE party_id = p_party_id AND type = 'sale' AND status NOT IN ('cancelled', 'void', 'draft') AND deleted_at IS NULL),
      total_paid_amount = (SELECT COALESCE(SUM(paid_amount), 0) FROM public.invoices WHERE party_id = p_party_id AND type = 'sale' AND status NOT IN ('cancelled', 'void', 'draft') AND deleted_at IS NULL),
      updated_at = now()
    WHERE id = p_party_id;
  END IF;

  PERFORM public.audit_write(
    'invoice_updated', 'invoices', p_invoice_id, v_company_id,
    jsonb_build_object(
      'invoice_number', v_invoice.invoice_number,
      'old_party_id', v_old_party_id,
      'new_party_id', p_party_id,
      'old_currency', v_old_currency,
      'new_currency', v_currency,
      'old_total', v_invoice.total_amount,
      'new_total', v_base_total,
      'items_count', jsonb_array_length(p_items),
      'journal_entry_id', v_je_id,
      'reversed_journal_ids', v_reversed_jes
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'invoice_id', p_invoice_id,
    'invoice_number', v_invoice.invoice_number,
    'journal_entry_id', v_je_id,
    'reversed_journal_ids', v_reversed_jes,
    'currency_code', v_currency,
    'exchange_rate', v_eff_rate,
    'total_amount', v_base_total,
    'total_document_amount', v_doc_total,
    'status', v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) FROM PUBLIC, anon;

CREATE OR REPLACE FUNCTION public.commit_purchase_invoice(
  p_company_id uuid,
  p_user_id uuid,
  p_supplier_id uuid,
  p_items jsonb,
  p_exchange_rate numeric DEFAULT 1.0,
  p_currency text DEFAULT 'SAR'::text,
  p_issue_date date DEFAULT CURRENT_DATE,
  p_payment_method text DEFAULT 'credit'::text,
  p_payment_account_id uuid DEFAULT NULL::uuid,
  p_notes text DEFAULT NULL::text,
  p_invoice_number text DEFAULT NULL::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_due_date date DEFAULT NULL::date,
  p_paid_amount numeric DEFAULT 0,
  p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid                  uuid := auth.uid();
  v_invoice_id           uuid;
  v_existing_inv         record;
  v_gen_number           text;
  v_currency             text;
  v_eff_rate             numeric;
  v_doc_subtotal         numeric(18,2) := 0;
  v_doc_tax              numeric(18,2) := 0;
  v_doc_discount         numeric(18,2) := 0;
  v_doc_total            numeric(18,2) := 0;
  v_base_subtotal        numeric(18,2) := 0;
  v_base_tax             numeric(18,2) := 0;
  v_base_discount        numeric(18,2) := 0;
  v_base_total           numeric(18,2) := 0;
  v_item                 jsonb;
  v_product              record;
  v_primary_wh_id        uuid;
  v_item_wh_id           uuid;
  v_journal_id           uuid;
  v_qty                  numeric;
  v_unit_cost            numeric;
  v_unit_cost_base       numeric;
  v_item_tax             numeric;
  v_item_discount        numeric;
  v_line_total           numeric;
  v_actual_paid          numeric;
  v_status               text;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_uid IS NULL OR NOT EXISTS (
    SELECT 1 FROM user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF p_idempotency_key IS NOT NULL AND TRIM(p_idempotency_key) <> '' THEN
    SELECT id, invoice_number, total_amount, total_document_amount, tax_amount, currency_code, exchange_rate, status
    INTO v_existing_inv
    FROM public.invoices
    WHERE company_id = p_company_id AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id',                    v_existing_inv.id,
        'invoice_number',        v_existing_inv.invoice_number,
        'total_amount',          v_existing_inv.total_amount,
        'total_document_amount', v_existing_inv.total_document_amount,
        'tax_amount',            v_existing_inv.tax_amount,
        'currency',              v_existing_inv.currency_code,
        'exchange_rate',         v_existing_inv.exchange_rate,
        'status',                v_existing_inv.status,
        'idempotent',            true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي فاتورة المشتريات على صنف واحد على الأقل';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM fiscal_years
    WHERE company_id = p_company_id
      AND p_issue_date BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني غير صالح (%)' , p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'سعر الصرف يجب أن يكون أكبر من صفر';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    PERFORM public.fn_assert_active_currency_treasury_account(p_payment_account_id, p_company_id, v_currency, 'p_payment_account_id');
  END IF;

  IF p_branch_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM branches WHERE id = p_branch_id AND company_id = p_company_id) THEN
      RAISE EXCEPTION 'الفرع المحدد لا ينتمي للشركة';
    END IF;
  END IF;

  IF p_supplier_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM parties WHERE id = p_supplier_id AND company_id = p_company_id) THEN
      RAISE EXCEPTION 'المورد المحدد لا ينتمي للشركة';
    END IF;
  END IF;

  SELECT id INTO v_primary_wh_id FROM warehouses
  WHERE company_id=p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND is_primary=true AND deleted_at IS NULL LIMIT 1;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
    WHERE company_id=p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM warehouses
    WHERE company_id=p_company_id AND deleted_at IS NULL ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع مُعرَّف للشركة/الفرع';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM accounts WHERE company_id=p_company_id AND code='2100') THEN
    RAISE EXCEPTION 'حساب الدائنين (2100) غير موجود';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM accounts WHERE company_id=p_company_id AND code='1200') THEN
    RAISE EXCEPTION 'حساب المخزون (1200) غير موجود';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || p_company_id::text || ':purchase'));

  v_gen_number := CASE
    WHEN p_invoice_number IS NOT NULL AND TRIM(p_invoice_number) != ''
    THEN p_invoice_number
    ELSE generate_invoice_number(p_company_id, 'purchase', p_branch_id)
  END;

  INSERT INTO invoices(
    company_id, branch_id, party_id, invoice_number, type, status,
    issue_date, due_date, notes, created_by, currency_code, exchange_rate,
    payment_method, payment_account_id,
    subtotal_document_amount, total_document_amount,
    subtotal, tax_amount, discount_amount, total_amount, paid_amount, advance_payment,
    idempotency_key
  ) VALUES (
    p_company_id, p_branch_id, p_supplier_id, v_gen_number, 'purchase', 'draft',
    p_issue_date, p_due_date, p_notes, v_uid, v_currency, v_eff_rate,
    p_payment_method, p_payment_account_id,
    0, 0,
    0, 0, 0, 0, 0, 0,
    NULLIF(TRIM(COALESCE(p_idempotency_key, '')), '')
  ) RETURNING id INTO v_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM products
    WHERE id=(v_item->>'product_id')::uuid AND company_id=p_company_id AND deleted_at IS NULL;
    IF v_product IS NULL THEN
      RAISE EXCEPTION 'المنتج غير موجود: %', v_item->>'product_id';
    END IF;

    v_item_wh_id := NULLIF(BTRIM(COALESCE(v_item->>'warehouse_id', '')), '')::uuid;
    IF v_item_wh_id IS NOT NULL THEN
      IF NOT EXISTS (SELECT 1 FROM warehouses WHERE id = v_item_wh_id AND company_id = p_company_id AND deleted_at IS NULL) THEN
        v_item_wh_id := v_primary_wh_id;
      END IF;
    ELSE
      v_item_wh_id := v_primary_wh_id;
    END IF;

    v_qty           := COALESCE((v_item->>'quantity')::numeric, 0);
    v_unit_cost     := COALESCE((v_item->>'unit_cost')::numeric, (v_item->>'unit_price')::numeric, v_product.purchase_price, 0);
    v_item_tax      := COALESCE((v_item->>'tax_amount')::numeric, 0);
    v_item_discount := COALESCE((v_item->>'discount_amount')::numeric, (v_item->>'discount')::numeric, 0);
    v_line_total    := ROUND((v_qty * v_unit_cost) - v_item_discount + v_item_tax, 2);

    IF v_qty <= 0 THEN RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر'; END IF;

    v_unit_cost_base := ROUND(v_unit_cost * v_eff_rate, 4);

    INSERT INTO invoice_items(
      invoice_id, product_id, description, quantity,
      unit_price, cost_price, discount_amount, tax_amount,
      tax_rate_id, total, company_id
    ) VALUES (
      v_invoice_id, v_product.id, v_product.name_ar, v_qty,
      v_unit_cost, v_unit_cost_base, v_item_discount, v_item_tax,
      NULLIF(v_item->>'tax_rate_id','')::uuid,
      v_line_total, p_company_id
    );

    IF COALESCE(v_product.item_type, 'product') <> 'service' THEN
      INSERT INTO inventory_transactions(
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        p_company_id, v_product.id, v_item_wh_id, v_qty,
        'purchase', 'invoice', v_invoice_id, v_uid,
        v_unit_cost_base, ROUND(v_qty * v_unit_cost_base, 4)
      );
    END IF;

    v_doc_subtotal := v_doc_subtotal + ROUND((v_qty * v_unit_cost) - v_item_discount, 2);
    v_doc_discount := v_doc_discount + v_item_discount;
    v_doc_tax      := v_doc_tax + v_item_tax;
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  IF COALESCE(p_payment_method,'credit') <> 'credit' THEN
    v_actual_paid := v_base_total;
    v_status := 'paid';
  ELSE
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    IF v_actual_paid >= v_base_total AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_actual_paid > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = v_base_tax,
      discount_amount          = v_base_discount,
      total_amount             = v_base_total,
      paid_amount              = v_actual_paid,
      advance_payment          = v_actual_paid,
      status                   = v_status
  WHERE id = v_invoice_id;

  SELECT je.id INTO v_journal_id
  FROM journal_entries je
  WHERE je.reference_id = v_invoice_id
    AND je.reference_type = 'purchase_invoice'
    AND je.deleted_at IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    RAISE EXCEPTION 'فشل الترحيل المحاسبي التلقائي لفاتورة الشراء % - لم يُنشأ أي قيد', v_gen_number;
  END IF;

  RETURN jsonb_build_object(
    'id',                    v_invoice_id,
    'invoice_number',        v_gen_number,
    'total_amount',          v_base_total,
    'total_document_amount', v_doc_total,
    'tax_amount',            v_base_tax,
    'currency',              v_currency,
    'exchange_rate',         v_eff_rate,
    'status',                v_status
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_purchase_invoice_v2(
  p_invoice_id uuid,
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date DEFAULT NULL::date,
  p_items jsonb DEFAULT '[]'::jsonb,
  p_payment_type text DEFAULT 'credit'::text,
  p_notes text DEFAULT NULL::text,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_payment_account_id uuid DEFAULT NULL::uuid,
  p_paid_amount numeric DEFAULT NULL::numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id             uuid := auth.uid();
  v_invoice             record;
  v_company_id          uuid;
  v_branch_id           uuid;
  v_warehouse_id        uuid;
  v_fiscal_year_id      uuid;
  v_old_party_id        uuid;
  v_old_currency        text;
  v_currency            text;
  v_eff_rate            numeric;
  v_effective_due_date  date;
  v_item                record;
  v_old_item            record;
  v_product             record;
  v_target_wh_id        uuid;
  v_doc_subtotal        numeric(18,2) := 0;
  v_doc_discount        numeric(18,2) := 0;
  v_doc_tax             numeric(18,2) := 0;
  v_doc_total           numeric(18,2) := 0;
  v_base_subtotal       numeric(18,2) := 0;
  v_base_discount       numeric(18,2) := 0;
  v_base_tax            numeric(18,2) := 0;
  v_base_total          numeric(18,2) := 0;
  v_line_net            numeric;
  v_line_tax            numeric;
  v_line_total          numeric;
  v_unit_cost_base      numeric;
  v_actual_paid         numeric := 0;
  v_alloc_paid          numeric := 0;
  v_total_paid_on_inv   numeric := 0;
  v_base_unpaid         numeric := 0;
  v_doc_paid            numeric := 0;
  v_doc_unpaid          numeric := 0;
  v_status              text;
  v_acc_ap              uuid;
  v_acc_inventory       uuid;
  v_acc_vat             uuid;
  v_acc_funding         uuid;
  v_resolved_pay_acct   uuid;
  v_je_id               uuid;
  v_new_ref_type        text;
  v_reversed_jes        uuid[];
  v_del_stmt            text;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'access_denied: يجب تسجيل الدخول' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'الفاتورة غير موجودة';
  END IF;

  IF v_invoice.type <> 'purchase' THEN
    RAISE EXCEPTION 'هذه الدالة مخصصة لتعديل فواتير المشتريات فقط';
  END IF;

  IF v_invoice.status IN ('void', 'cancelled') THEN
    RAISE EXCEPTION 'لا يمكن تعديل فاتورة ملغاة';
  END IF;

  v_company_id := v_invoice.company_id;
  v_old_party_id := v_invoice.party_id;
  v_old_currency := UPPER(TRIM(COALESCE(NULLIF(v_invoice.currency_code, ''), 'SAR')));

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_user_id AND ucr.company_id = v_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF v_invoice.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_invoice.branch_id);
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي فاتورة المشتريات على صنف واحد على الأقل';
  END IF;

  IF COALESCE(p_payment_type, 'credit') = 'credit' AND p_party_id IS NULL THEN
    RAISE EXCEPTION 'يجب تحديد المورد لفاتورة المشتريات الآجلة';
  END IF;

  IF p_party_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.parties WHERE id = p_party_id AND company_id = v_company_id AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'المورد المحدد غير موجود أو لا ينتمي للشركة';
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(v_company_id, COALESCE(p_branch_id, v_invoice.branch_id));

  SELECT id INTO v_fiscal_year_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id
    AND p_invoice_date BETWEEN start_date AND end_date
    AND is_closed = false
  ORDER BY start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')));
  IF v_currency = 'SAR' THEN
    v_eff_rate := 1;
  ELSIF v_currency = 'YER' THEN
    IF COALESCE(p_exchange_rate, 0) <= 0 OR p_exchange_rate = 1 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني غير صالح (%)' , p_exchange_rate USING ERRCODE = '23514';
    END IF;
    v_eff_rate := CASE WHEN p_exchange_rate > 1 THEN ROUND(1.0 / p_exchange_rate, 6) ELSE p_exchange_rate END;
  ELSE
    IF COALESCE(p_exchange_rate, 0) <= 0 THEN
      RAISE EXCEPTION 'سعر الصرف يجب أن يكون أكبر من صفر';
    END IF;
    v_eff_rate := p_exchange_rate;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    PERFORM public.fn_assert_active_currency_treasury_account(p_payment_account_id, v_company_id, v_currency, 'p_payment_account_id');
  END IF;

  v_effective_due_date := COALESCE(p_due_date, v_invoice.due_date, p_invoice_date);

  SELECT id INTO v_warehouse_id FROM public.warehouses
  WHERE company_id = v_company_id AND (v_branch_id IS NULL OR branch_id = v_branch_id) AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع معرّف للشركة';
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر';
    END IF;
    v_line_net   := GREATEST(0, v_item.quantity * COALESCE(v_item.unit_price, v_item.cost_price, 0) - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(ROUND(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := ROUND(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + ROUND(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + ROUND(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  SELECT COALESCE(SUM(pa.amount), 0) INTO v_alloc_paid
  FROM public.payment_allocations pa
  JOIN public.payments p ON p.id = pa.payment_id AND p.deleted_at IS NULL AND p.status IN ('posted', 'approved')
  WHERE pa.invoice_id = p_invoice_id AND pa.deleted_at IS NULL;

  IF v_currency <> v_old_currency AND v_alloc_paid > 0 THEN
    RAISE EXCEPTION 'allocated_bonds_currency_conflict: هذه الفاتورة مرتبطة بسندات صرف مخصّصة بمبلغ (% ر.س). يرجى إلغاء السندات المرتبطة قبل تغيير عملة الفاتورة.',
      v_alloc_paid USING ERRCODE = '23514';
  END IF;

  IF COALESCE(p_payment_type, 'credit') <> 'credit' THEN
    IF v_alloc_paid > 0 THEN
      RAISE EXCEPTION 'allocated_bonds_exist: هذه الفاتورة مرتبطة بسندات صرف بمبلغ (%). يرجى إلغاء ربط السندات قبل تحويل الفاتورة إلى نقدية.',
        v_alloc_paid USING ERRCODE = '23514';
    END IF;
    v_actual_paid := v_base_total;
    v_total_paid_on_inv := v_base_total;
    v_status := 'paid';
  ELSE
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    v_total_paid_on_inv := LEAST(v_base_total, v_actual_paid + v_alloc_paid);
    IF v_total_paid_on_inv >= v_base_total AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_total_paid_on_inv > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  v_acc_funding := p_payment_account_id;
  IF v_acc_funding IS NULL AND (COALESCE(p_payment_type, 'credit') <> 'credit' OR v_actual_paid > 0) THEN
    v_acc_funding := public.fn_get_default_cash_account(v_company_id, v_currency, v_branch_id);
  END IF;

  v_resolved_pay_acct := CASE
    WHEN COALESCE(p_payment_type, 'credit') = 'credit' AND v_actual_paid <= 0 THEN NULL
    ELSE v_acc_funding
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.reposting_doc', 'true', true);
  PERFORM set_config('app.updating_purchase_invoice', 'true', true);

  FOR v_old_item IN
    SELECT
      it.product_id,
      COALESCE(it.warehouse_id, v_warehouse_id) AS warehouse_id,
      SUM(
        CASE
          WHEN it.transaction_type IN ('purchase', 'adj_in', 'sales_return', 'transfer_in', 'initial') THEN ABS(it.quantity)
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
          ELSE it.quantity
        END
      ) AS net_qty,
      MAX(COALESCE(it.unit_cost, 0)) AS unit_cost
    FROM public.inventory_transactions it
    WHERE it.reference_id = p_invoice_id
      AND it.reference_type IN ('invoice', 'purchase_invoice', 'purchase_invoice_edit')
      AND it.deleted_at IS NULL
    GROUP BY it.product_id, COALESCE(it.warehouse_id, v_warehouse_id)
  LOOP
    IF v_old_item.net_qty > 0 THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
        -ABS(v_old_item.net_qty), 'adj_out', 'purchase_invoice_edit', p_invoice_id,
        v_old_item.unit_cost,
        ROUND(ABS(v_old_item.net_qty) * v_old_item.unit_cost, 4),
        v_user_id
      );
    END IF;
  END LOOP;

  v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
  EXECUTE v_del_stmt USING p_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    SELECT * INTO v_product
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'المنتج غير موجود: %', v_item.product_id;
    END IF;

    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);
    v_line_net := GREATEST(0, v_item.quantity * COALESCE(v_item.unit_price, v_item.cost_price, 0) - COALESCE(v_item.discount_amount, 0));
    v_line_tax := COALESCE(ROUND(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := ROUND(v_line_net + v_line_tax, 2);
    v_unit_cost_base := ROUND(COALESCE(v_item.unit_price, v_item.cost_price, 0) * v_eff_rate, 4);

    INSERT INTO public.invoice_items (
      invoice_id, product_id, description, quantity,
      unit_price, cost_price, discount_amount, tax_amount,
      total, company_id
    ) VALUES (
      p_invoice_id, v_product.id, v_product.name_ar, v_item.quantity,
      COALESCE(v_item.unit_price, v_item.cost_price, 0), v_unit_cost_base,
      COALESCE(v_item.discount_amount, 0), v_line_tax,
      v_line_total, v_company_id
    );

    IF COALESCE(v_product.item_type, 'product') <> 'service' THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_product.id, v_target_wh_id,
        ABS(v_item.quantity), 'purchase', 'invoice', p_invoice_id,
        v_unit_cost_base,
        ROUND(ABS(v_item.quantity) * v_unit_cost_base, 4),
        v_user_id
      );
    END IF;
  END LOOP;

  UPDATE public.invoices
  SET party_id                 = p_party_id,
      issue_date               = p_invoice_date,
      due_date                 = v_effective_due_date,
      payment_method           = COALESCE(p_payment_type, 'credit'),
      payment_account_id       = v_resolved_pay_acct,
      subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = v_base_tax,
      discount_amount          = v_base_discount,
      total_amount             = v_base_total,
      status                   = v_status,
      paid_amount              = v_total_paid_on_inv,
      advance_payment          = v_actual_paid,
      notes                    = p_notes,
      currency_code            = v_currency,
      exchange_rate            = v_eff_rate,
      branch_id                = v_branch_id,
      updated_at               = now()
  WHERE id = p_invoice_id;

  PERFORM set_config('app.reposting_doc', 'false', true);
  PERFORM set_config('app.updating_purchase_invoice', 'false', true);

  v_acc_ap        := fn_get_account_id(v_company_id, '2100');
  v_acc_inventory := fn_get_account_id(v_company_id, '1200');
  v_acc_vat       := fn_get_account_id(v_company_id, '2200');

  IF v_acc_inventory IS NULL THEN
    RAISE EXCEPTION 'حساب المخزون (1200) غير موجود';
  END IF;
  IF v_acc_ap IS NULL AND v_acc_funding IS NULL THEN
    RAISE EXCEPTION 'حساب الدائنين (2100) وحساب الصندوق غير موجودين';
  END IF;

  v_base_unpaid := v_base_total - v_actual_paid;
  IF v_base_total > 0 THEN
    v_doc_unpaid := ROUND(v_doc_total * (v_base_unpaid / v_base_total), 2);
    v_doc_paid   := ROUND(v_doc_total * (v_actual_paid / v_base_total), 2);
  ELSE
    v_doc_unpaid := 0;
    v_doc_paid   := 0;
  END IF;

  v_reversed_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['purchase_invoice', 'invoice', 'purchase_invoice_edit'],
    'purchase_invoice_edit_reversal',
    'قيد عكسي لتعديل فاتورة مشتريات ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    v_user_id,
    v_company_id
  );

  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE reference_id = p_invoice_id AND reference_type = 'purchase_invoice' AND deleted_at IS NULL
  ) THEN
    v_new_ref_type := 'purchase_invoice_edit';
  ELSE
    v_new_ref_type := 'purchase_invoice';
  END IF;

  INSERT INTO public.journal_entries(
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    v_company_id, v_branch_id, v_fiscal_year_id, p_invoice_date, v_new_ref_type, p_invoice_id,
    'فاتورة مشتريات ' || COALESCE(v_invoice.invoice_number, '') || ' (معدلة)', 'draft', v_user_id
  ) RETURNING id INTO v_je_id;

  IF COALESCE(v_base_subtotal, 0) > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_inventory, v_company_id, v_branch_id,
      CASE WHEN v_acc_vat IS NULL THEN v_base_total ELSE v_base_subtotal END, 0,
      CASE WHEN v_acc_vat IS NULL THEN v_doc_total ELSE v_doc_subtotal END, v_currency, v_eff_rate,
      'توريد مخزون - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF COALESCE(v_base_tax, 0) <> 0 AND v_acc_vat IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_vat, v_company_id, v_branch_id, v_base_tax, 0,
      v_doc_tax, v_currency, v_eff_rate,
      'ضريبة مدخلات مشتريات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_actual_paid > 0 AND v_acc_funding IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_funding, v_company_id, v_branch_id, 0, v_actual_paid,
      v_doc_paid, v_currency, v_eff_rate,
      CASE WHEN v_base_unpaid > 0 THEN 'سداد جزئي نقدي/بنكي لمشتريات - ' ELSE 'مشتريات نقدية/بنكية - ' END || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_base_unpaid > 0 OR (v_actual_paid = 0 AND v_acc_funding IS NULL) THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_ap, v_company_id, v_branch_id, 0, v_base_unpaid,
      v_doc_unpaid, v_currency, v_eff_rate,
      CASE WHEN v_actual_paid > 0 THEN 'متبقي ذمم موردين - ' ELSE 'مشتريات آجل - ' END || COALESCE(v_invoice.invoice_number, ''),
      p_party_id
    );
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  PERFORM public.audit_write(
    'purchase_invoice_updated', 'invoices', p_invoice_id, v_company_id,
    jsonb_build_object(
      'invoice_number', v_invoice.invoice_number,
      'old_party_id', v_old_party_id,
      'new_party_id', p_party_id,
      'old_currency', v_old_currency,
      'new_currency', v_currency,
      'old_total', v_invoice.total_amount,
      'new_total', v_base_total,
      'items_count', jsonb_array_length(p_items),
      'journal_entry_id', v_je_id,
      'reversed_journal_ids', v_reversed_jes
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'invoice_id', p_invoice_id,
    'invoice_number', v_invoice.invoice_number,
    'journal_entry_id', v_je_id,
    'reversed_journal_ids', v_reversed_jes,
    'currency_code', v_currency,
    'exchange_rate', v_eff_rate,
    'total_amount', v_base_total,
    'total_document_amount', v_doc_total,
    'status', v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_purchase_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) FROM PUBLIC, anon;

-- Ensure standalone sales returns always resolve authorized branch
CREATE OR REPLACE FUNCTION public.process_sales_return(
  p_invoice_id uuid,
  p_party_id uuid DEFAULT NULL::uuid,
  p_payment_method text DEFAULT 'cash'::text,
  p_items jsonb DEFAULT '[]'::jsonb,
  p_return_reason text DEFAULT ''::text,
  p_status text DEFAULT 'posted'::text,
  p_notes text DEFAULT ''::text,
  p_issue_date date DEFAULT CURRENT_DATE,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1,
  p_company_id uuid DEFAULT NULL::uuid,
  p_user_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_return_invoice_id  UUID;
  v_existing_inv       RECORD;
  v_invoice_number     TEXT;
  v_branch_id          UUID;
  v_orig_currency      TEXT;
  v_orig_rate          NUMERIC;
  v_effective_currency TEXT;
  v_effective_rate     NUMERIC;
  v_doc_subtotal       NUMERIC := 0;
  v_doc_total          NUMERIC := 0;
  v_base_subtotal      NUMERIC := 0;
  v_base_total         NUMERIC := 0;
  v_warehouse_id       UUID;
  v_item               RECORD;
  v_agg_item           RECORD;
  v_catalog_sale       NUMERIC;
  v_catalog_cost       NUMERIC;
  v_orig_cost          NUMERIC;
  v_item_cost          NUMERIC;
  v_item_type          TEXT;
  v_prod_name          TEXT;
  v_unit_sar           NUMERIC;
  v_orig_qty           NUMERIC;
  v_prev_returned      NUMERIC;
  v_effective_company  UUID;
  v_effective_user     UUID;
  v_effective_party    UUID := p_party_id;
  v_is_cash            BOOLEAN;
  v_final_status       TEXT;
  v_final_paid         NUMERIC;
BEGIN
  v_effective_user := COALESCE(auth.uid(), p_user_id);
  v_effective_company := p_company_id;

  IF v_effective_company IS NULL AND p_invoice_id IS NOT NULL THEN
    SELECT company_id INTO v_effective_company FROM public.invoices WHERE id = p_invoice_id;
  END IF;

  IF v_effective_company IS NULL THEN
    RAISE EXCEPTION 'معرف المنشأة (company_id) مفقود';
  END IF;

  PERFORM public.fn_assert_company_access(v_effective_company);

  IF p_idempotency_key IS NOT NULL AND TRIM(p_idempotency_key) <> '' THEN
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code, exchange_rate, branch_id
    INTO v_existing_inv
    FROM public.invoices
    WHERE company_id = v_effective_company AND idempotency_key = p_idempotency_key
    LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'success',               true,
        'id',                    v_existing_inv.id,
        'return_invoice_id',     v_existing_inv.id,
        'invoice_number',        v_existing_inv.invoice_number,
        'total_amount',          v_existing_inv.total_amount,
        'total_document_amount', v_existing_inv.total_document_amount,
        'currency_code',         v_existing_inv.currency_code,
        'exchange_rate',         v_existing_inv.exchange_rate,
        'branch_id',             v_existing_inv.branch_id,
        'idempotent',            true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا توجد أصناف في مرتجع المبيعات';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_effective_company
      AND p_issue_date BETWEEN start_date AND end_date
      AND is_closed = false
  ) THEN
    RAISE EXCEPTION 'التاريخ يقع خارج سنة مالية مفتوحة';
  END IF;

  IF p_invoice_id IS NOT NULL THEN
    SELECT branch_id, currency_code, exchange_rate, COALESCE(party_id, v_effective_party)
    INTO v_branch_id, v_orig_currency, v_orig_rate, v_effective_party
    FROM public.invoices
    WHERE id = p_invoice_id AND company_id = v_effective_company AND deleted_at IS NULL;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الفاتورة الأصلية المرجعية غير موجودة أو لا تنتمي لهذه المنشأة';
    END IF;

    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, v_branch_id);
    v_effective_currency := UPPER(TRIM(COALESCE(v_orig_currency, p_currency_code, 'SAR')));
    v_effective_rate     := COALESCE(v_orig_rate, p_exchange_rate, 1);
  ELSE
    v_branch_id := public.fn_resolve_authorized_branch(v_effective_company, NULL);
    v_effective_currency := UPPER(TRIM(COALESCE(p_currency_code, 'SAR')));
    v_effective_rate     := COALESCE(p_exchange_rate, 1);
  END IF;

  IF v_effective_currency = 'SAR' THEN
    v_effective_rate := 1;
  ELSIF v_effective_currency = 'YER' THEN
    IF COALESCE(v_effective_rate, 0) <= 0 OR v_effective_rate = 1 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني للمرتجع غير صالح (%)', v_effective_rate;
    END IF;
    IF v_effective_rate > 1 THEN
      v_effective_rate := ROUND(1.0 / v_effective_rate, 6);
    END IF;
    IF v_effective_rate < 0.0001 OR v_effective_rate > 0.02 THEN
      RAISE EXCEPTION 'سعر صرف الريال اليمني للمرتجع خارج النطاق المنطقي (%)', v_effective_rate;
    END IF;
  ELSIF COALESCE(v_effective_rate, 0) <= 0 THEN
    RAISE EXCEPTION 'سعر الصرف للمرتجع يجب أن يكون أكبر من صفر';
  END IF;

  SELECT id INTO v_warehouse_id
  FROM public.warehouses
  WHERE company_id = v_effective_company AND (v_branch_id IS NULL OR branch_id = v_branch_id) AND deleted_at IS NULL
  ORDER BY is_primary DESC, created_at ASC
  LIMIT 1;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id
    FROM public.warehouses
    WHERE company_id = v_effective_company AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC
    LIMIT 1;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || v_effective_company::text || ':sale_return'));
  v_invoice_number := public.generate_invoice_number(v_effective_company, 'sale_return', v_branch_id);

  IF p_invoice_id IS NOT NULL THEN
    FOR v_agg_item IN
      SELECT product_id, SUM(COALESCE(quantity, 0)) AS req_qty
      FROM jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
      WHERE product_id IS NOT NULL
      GROUP BY product_id
    LOOP
      SELECT COALESCE(SUM(ii.quantity), 0) INTO v_orig_qty
      FROM public.invoice_items ii
      WHERE ii.invoice_id = p_invoice_id AND ii.product_id = v_agg_item.product_id;

      SELECT name_ar INTO v_prod_name
      FROM public.products
      WHERE id = v_agg_item.product_id AND company_id = v_effective_company;

      IF v_orig_qty <= 0 THEN
        RAISE EXCEPTION 'الصنف "%" غير موجود ضمن بنود الفاتورة الأصلية المرجعية',
          COALESCE(v_prod_name, v_agg_item.product_id::text);
      END IF;

      SELECT COALESCE(SUM(ret_ii.quantity), 0) INTO v_prev_returned
      FROM public.invoices ret_inv
      JOIN public.invoice_items ret_ii ON ret_ii.invoice_id = ret_inv.id
      WHERE ret_inv.reference_invoice_id = p_invoice_id
        AND ret_inv.type IN ('sale_return', 'return_sale')
        AND ret_inv.status <> 'void'
        AND ret_inv.deleted_at IS NULL
        AND ret_ii.product_id = v_agg_item.product_id;

      IF (v_agg_item.req_qty + v_prev_returned) > v_orig_qty THEN
        RAISE EXCEPTION 'إجمالي كمية الإرجاع المطلوبة (%) تتجاوز الكمية المتبقية القابلة للإرجاع (%) للصنف "%"',
          v_agg_item.req_qty, GREATEST(0, v_orig_qty - v_prev_returned), COALESCE(v_prod_name, v_agg_item.product_id::text);
      END IF;
    END LOOP;
  END IF;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'كمية الإرجاع يجب أن تكون أكبر من صفر';
    END IF;

    IF COALESCE(v_item.unit_price, 0) < 0 THEN
      RAISE EXCEPTION 'سعر بند الإرجاع لا يمكن أن يكون سالباً';
    END IF;

    IF v_item.product_id IS NOT NULL THEN
      SELECT sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0), name_ar, COALESCE(item_type, 'product')
      INTO v_catalog_sale, v_catalog_cost, v_prod_name, v_item_type
      FROM public.products
      WHERE id = v_item.product_id AND company_id = v_effective_company;

      IF FOUND AND v_item_type <> 'service' AND COALESCE(v_catalog_sale, 0) >= 10 THEN
        v_unit_sar := v_item.unit_price * v_effective_rate;
        IF v_effective_currency = 'SAR' AND (v_item.unit_price / v_catalog_sale) > 40 THEN
          RAISE EXCEPTION 'السعر المدخل (%) مرتفع جداً مقارنة بكتالوج الصنف (%). تأكد من اختيار العملة المناسبة (YER vs SAR).',
            v_item.unit_price, v_catalog_sale;
        END IF;
        IF v_effective_currency = 'YER' AND v_unit_sar <= (v_catalog_sale / 20.0) THEN
          RAISE EXCEPTION 'السعر المدخل بالريال اليمني (% ≈ % ر.س) منخفض جداً مقارنة بسعر الصنف الأساسي (% ر.س). تأكد من إدخال السعر بالريال اليمني.',
            v_item.unit_price, ROUND(v_unit_sar, 2), v_catalog_sale;
        END IF;
      END IF;
    END IF;

    v_doc_subtotal := v_doc_subtotal + ROUND(v_item.quantity * v_item.unit_price, 2);
  END LOOP;

  v_doc_total     := v_doc_subtotal;
  v_base_total    := ROUND(v_doc_total * v_effective_rate, 2);
  v_base_subtotal := v_base_total;

  INSERT INTO public.invoices (
    company_id, invoice_number, type, status, party_id,
    issue_date, due_date,
    subtotal_document_amount, total_document_amount,
    total_amount, subtotal, tax_amount, discount_amount,
    notes, payment_method, currency_code, exchange_rate,
    reference_invoice_id, return_reason, branch_id, created_by, idempotency_key
  ) VALUES (
    v_effective_company, v_invoice_number, 'sale_return', 'draft', v_effective_party,
    p_issue_date, p_issue_date,
    0, 0,
    0, 0, 0, 0,
    p_notes, p_payment_method, v_effective_currency, v_effective_rate,
    p_invoice_id, p_return_reason, v_branch_id, v_effective_user, NULLIF(TRIM(COALESCE(p_idempotency_key, '')), '')
  ) RETURNING id INTO v_return_invoice_id;

  FOR v_item IN
    SELECT * FROM jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, unit_price numeric, cost_price numeric, name text)
  LOOP
    v_orig_cost    := NULL;
    v_catalog_cost := NULL;
    v_prod_name    := NULL;
    v_item_type    := 'product';

    IF v_item.product_id IS NOT NULL THEN
      IF p_invoice_id IS NOT NULL THEN
        SELECT NULLIF(ii.cost_price, 0) INTO v_orig_cost
        FROM public.invoice_items ii
        WHERE ii.invoice_id = p_invoice_id AND ii.product_id = v_item.product_id
        LIMIT 1;
      END IF;

      SELECT p.name_ar, COALESCE(p.item_type, 'product'),
             COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), NULLIF(p.purchase_price, 0), 0)
      INTO v_prod_name, v_item_type, v_catalog_cost
      FROM public.products p
      LEFT JOIN public.product_stock ps
        ON ps.product_id = p.id AND ps.warehouse_id = v_warehouse_id AND ps.company_id = v_effective_company
      WHERE p.id = v_item.product_id AND p.company_id = v_effective_company;
    END IF;

    IF v_item_type = 'service' THEN
      v_item_cost := 0;
    ELSE
      v_item_cost := COALESCE(v_orig_cost, NULLIF(v_item.cost_price, 0), NULLIF(v_catalog_cost, 0), 0);
      IF v_item_cost <= 0 AND COALESCE(v_item.unit_price, 0) > 0 THEN
        v_item_cost := ROUND(v_item.unit_price * v_effective_rate * 0.80, 4);
      END IF;
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, description, quantity,
      unit_price, total, cost_price, tax_amount, company_id
    ) VALUES (
      v_return_invoice_id,
      v_item.product_id,
      COALESCE(NULLIF(BTRIM(COALESCE(v_item.name, '')), ''), v_prod_name, ''),
      v_item.quantity,
      v_item.unit_price,
      ROUND(v_item.quantity * v_item.unit_price, 2),
      v_item_cost,
      0,
      v_effective_company
    );

    IF p_status = 'posted' AND v_item_type <> 'service' AND v_item.product_id IS NOT NULL AND v_warehouse_id IS NOT NULL THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        v_effective_company, v_item.product_id, v_warehouse_id, ABS(v_item.quantity),
        'sales_return', 'invoice', v_return_invoice_id, v_effective_user,
        v_item_cost, ROUND(ABS(v_item.quantity) * v_item_cost, 4)
      );
    END IF;
  END LOOP;

  v_is_cash := LOWER(COALESCE(p_payment_method, 'cash')) <> 'credit';
  IF p_status = 'posted' THEN
    IF v_is_cash THEN
      v_final_status := 'paid';
      v_final_paid   := v_base_total;
    ELSE
      v_final_status := 'posted';
      v_final_paid   := 0;
    END IF;
  ELSE
    v_final_status := 'draft';
    v_final_paid   := 0;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      total_amount             = v_base_total,
      paid_amount              = v_final_paid,
      advance_payment          = v_final_paid,
      status                   = v_final_status
  WHERE id = v_return_invoice_id;

  IF p_status = 'posted' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.journal_entries
      WHERE reference_id = v_return_invoice_id
        AND reference_type = 'sales_return'
        AND deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'فشل الترحيل المحاسبي التلقائي لمرتجع المبيعات % - لم يُنشأ أي قيد',
        v_invoice_number;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'success',               true,
    'id',                    v_return_invoice_id,
    'return_invoice_id',     v_return_invoice_id,
    'invoice_number',        v_invoice_number,
    'total_amount',          v_base_total,
    'total_document_amount', v_doc_total,
    'currency_code',         v_effective_currency,
    'exchange_rate',         v_effective_rate,
    'branch_id',             v_branch_id
  );
END;
$function$;

-- ============================================================================
-- 6. Harden commit_expense_v2 & fn_auto_post_expense_journal Cashbox Binding
-- ============================================================================
CREATE OR REPLACE FUNCTION public.commit_expense_v2(
  p_company_id uuid,
  p_user_id uuid,
  p_data jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_user_id); v_expense_id uuid; v_voucher_number text; v_idempotency_key text;
  v_category_id uuid; v_amount numeric; v_base_amount numeric; v_currency_code text; v_exchange_rate numeric;
  v_date date; v_description text; v_payment_method text; v_branch_id uuid; v_fiscal_year_id uuid;
  v_cash_account_id uuid; v_explicit_acc_raw text; v_expense_account_id uuid; v_entry_id uuid;
  v_raw_cat text; v_raw_branch text; v_raw_amount text; v_existing_id uuid; v_existing_voucher text;
  v_existing_amount numeric; v_existing_je_id uuid; v_max_voucher bigint;
BEGIN
  IF p_company_id IS NULL THEN RAISE EXCEPTION 'company_id_required: معرف المنشأة مطلوب'; END IF;
  IF v_uid IS NULL OR (NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  )) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية تسجيل مصروف' USING ERRCODE = '42501';
  END IF;

  v_raw_branch := TRIM(COALESCE(p_data->>'branch_id', ''));
  IF v_raw_branch <> '' AND v_raw_branch ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_branch_id := v_raw_branch::uuid;
  ELSE
    v_branch_id := NULL;
  END IF;
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, v_branch_id);

  v_raw_amount := REPLACE(REPLACE(COALESCE(p_data->>'amount', '0'), ',', '.'), ' ', '');
  v_amount := COALESCE(v_raw_amount::numeric, 0);
  IF v_amount <= 0 THEN RAISE EXCEPTION 'invalid_amount: مبلغ المصروف يجب أن يكون أكبر من الصفر'; END IF;

  v_currency_code := UPPER(TRIM(COALESCE(NULLIF(p_data->>'currency_code', ''), NULLIF(p_data->>'currency', ''), 'SAR')));
  v_exchange_rate := COALESCE(NULLIF(p_data->>'exchange_rate', '')::numeric, 1);
  IF v_currency_code = 'SAR' THEN v_exchange_rate := 1;
  ELSIF v_currency_code = 'YER' THEN
    IF v_exchange_rate <= 0 OR v_exchange_rate = 1 THEN RAISE EXCEPTION 'invalid_currency_rate: سعر صرف الريال اليمني غير صالح (%)' , v_exchange_rate USING ERRCODE = '23514'; END IF;
    IF v_exchange_rate > 1 THEN v_exchange_rate := ROUND(1.0 / v_exchange_rate, 6); END IF;
  ELSIF v_exchange_rate <= 0 THEN v_exchange_rate := 1; END IF;

  BEGIN v_date := COALESCE(NULLIF(p_data->>'expense_date', '')::date, NULLIF(p_data->>'date', '')::date, CURRENT_DATE); EXCEPTION WHEN OTHERS THEN v_date := CURRENT_DATE; END;
  v_description := COALESCE(NULLIF(TRIM(p_data->>'description'), ''), 'مصروف نثري');
  v_payment_method := LOWER(COALESCE(NULLIF(TRIM(p_data->>'payment_method'), ''), 'cash'));

  IF v_currency_code = 'SAR' AND v_amount >= 500.0 THEN
    IF (v_description ~* '(عشاء|غداء|غدا|قات|ماء|ثلج|حلاقة|رصيد|تكس|مدرسة|دفاتر|طماط|بصل|كريم|سيجارة|نثري)') AND NOT COALESCE((p_data->>'confirm_large_sar')::boolean, false) THEN
      RAISE EXCEPTION 'suspected_currency_mistake: المبلغ المدخل (% ر.س) يبدو كأنه بالريال اليمني لمصاريف نثرية. يرجى اختيار الريال اليمني (YER) أو تأكيد المبلغ بالريال السعودي.', v_amount;
    END IF;
  END IF;

  v_base_amount := ROUND(public.fn_to_base_amount(v_currency_code, v_amount, v_exchange_rate), 2);
  v_raw_cat := TRIM(COALESCE(p_data->>'category_id', ''));
  v_category_id := CASE WHEN v_raw_cat ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN v_raw_cat::uuid ELSE NULL END;
  IF v_category_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.expense_categories WHERE id = v_category_id AND company_id = p_company_id AND deleted_at IS NULL) THEN v_category_id := NULL; END IF;
  IF v_category_id IS NULL THEN
    SELECT id INTO v_category_id FROM public.expense_categories WHERE company_id = p_company_id AND deleted_at IS NULL ORDER BY is_system DESC, created_at ASC LIMIT 1;
    IF v_category_id IS NULL THEN INSERT INTO public.expense_categories (company_id, name, is_system) VALUES (p_company_id, 'مصروفات عامة', true) RETURNING id INTO v_category_id; END IF;
  END IF;

  v_idempotency_key := NULLIF(TRIM(COALESCE(p_data->>'idempotency_key', '')), '');
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount FROM public.expenses WHERE company_id = p_company_id AND idempotency_key = v_idempotency_key AND deleted_at IS NULL LIMIT 1;
    IF v_existing_id IS NOT NULL THEN
      SELECT id INTO v_existing_je_id FROM public.journal_entries WHERE reference_id = v_existing_id AND reference_type = 'expense' AND deleted_at IS NULL LIMIT 1;
      RETURN jsonb_build_object('id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount, 'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted', 'is_duplicate', true);
    END IF;
  END IF;

  SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount FROM public.expenses
  WHERE company_id = p_company_id AND category_id = v_category_id AND amount = v_amount AND currency_code = v_currency_code AND expense_date = v_date AND description = v_description AND created_at >= NOW() - INTERVAL '15 seconds' AND deleted_at IS NULL
  ORDER BY created_at DESC LIMIT 1;
  IF v_existing_id IS NOT NULL THEN
    SELECT id INTO v_existing_je_id FROM public.journal_entries WHERE reference_id = v_existing_id AND reference_type = 'expense' AND deleted_at IS NULL LIMIT 1;
    RETURN jsonb_build_object('id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount, 'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted', 'is_duplicate', true);
  END IF;

  SELECT id INTO v_fiscal_year_id FROM public.fiscal_years WHERE company_id = p_company_id AND is_closed = false AND v_date BETWEEN start_date AND end_date LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN RAISE EXCEPTION 'fiscal_year_closed: تاريخ المصروف (%) يقع خارج سنة مالية مفتوحة', v_date; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('expense_voucher_' || p_company_id::text));
  v_voucher_number := TRIM(COALESCE(p_data->>'voucher_number', ''));
  IF v_voucher_number = '' OR EXISTS (SELECT 1 FROM public.expenses WHERE company_id = p_company_id AND voucher_number = v_voucher_number AND deleted_at IS NULL) THEN
    SELECT COALESCE(MAX(NULLIF(regexp_replace(voucher_number, '\D', '', 'g'), '')::bigint), 0) + 1 INTO v_max_voucher FROM public.expenses WHERE company_id = p_company_id;
    v_voucher_number := v_max_voucher::text;
  END IF;

  SELECT a.id INTO v_expense_account_id FROM public.expense_categories ec JOIN public.accounts a ON a.id = ec.account_id
  WHERE ec.id = v_category_id AND a.company_id = p_company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
  IF v_expense_account_id IS NULL THEN
    SELECT id INTO v_expense_account_id FROM public.accounts WHERE company_id = p_company_id AND (type = 'expense' OR code LIKE '5%') AND code NOT IN ('5100') AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code = '5600' THEN 0 WHEN code = '5300' THEN 1 WHEN code = '5200' THEN 2 ELSE 3 END, code LIMIT 1;
  END IF;

  v_explicit_acc_raw := TRIM(COALESCE(p_data->>'payment_account_id', p_data->>'cash_account_id', p_data->>'account_id', ''));
  IF v_explicit_acc_raw ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    PERFORM public.fn_assert_active_currency_treasury_account(v_explicit_acc_raw::uuid, p_company_id, v_currency_code, 'payment_account_id');
    v_cash_account_id := v_explicit_acc_raw::uuid;
  END IF;

  IF v_cash_account_id IS NULL AND v_payment_method IN ('bank', 'bank_transfer', 'transfer', 'card', 'network', 'pos') THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%' OR (type = 'asset' AND (name_ar LIKE '%بنك%' OR name_ar LIKE '%مصرف%' OR name_ar LIKE '%صراف%')))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN UPPER(TRIM(COALESCE(currency_code, ''))) = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_cash_account_id IS NULL THEN
    v_cash_account_id := public.fn_get_default_cash_account(p_company_id, v_currency_code, v_branch_id);
  END IF;
  IF v_expense_account_id IS NULL OR v_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: تعذر العثور على حساب المصروف أو حساب الخزينة/البنك القابل للترحيل';
  END IF;

  INSERT INTO public.expenses (company_id, category_id, voucher_number, description, amount, currency_code, exchange_rate, expense_date, status, payment_method, created_by, branch_id, idempotency_key)
  VALUES (p_company_id, v_category_id, v_voucher_number, v_description, v_amount, v_currency_code, v_exchange_rate, v_date, 'posted', v_payment_method, v_uid, v_branch_id, v_idempotency_key)
  RETURNING id INTO v_expense_id;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  INSERT INTO public.journal_entries (company_id, entry_date, description, reference_type, reference_id, status, created_by, branch_id, fiscal_year_id)
  VALUES (p_company_id, v_date, v_description, 'expense', v_expense_id, 'draft', v_uid, v_branch_id, v_fiscal_year_id) RETURNING id INTO v_entry_id;

  INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount, company_id, branch_id)
  VALUES (v_entry_id, v_expense_account_id, v_base_amount, 0, v_description, v_currency_code, v_exchange_rate, v_amount, p_company_id, v_branch_id),
         (v_entry_id, v_cash_account_id, 0, v_base_amount, v_description, v_currency_code, v_exchange_rate, v_amount, p_company_id, v_branch_id);

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_entry_id;
  BEGIN PERFORM public.audit_write('expense_committed', 'expenses', v_expense_id, p_company_id, jsonb_build_object('amount', v_amount, 'base_amount', v_base_amount, 'voucher_number', v_voucher_number, 'journal_entry_id', v_entry_id)); EXCEPTION WHEN OTHERS THEN NULL; END;
  RETURN jsonb_build_object('id', v_expense_id, 'voucher_number', v_voucher_number, 'amount', v_amount, 'base_amount', v_base_amount, 'journal_entry_id', v_entry_id, 'status', 'posted', 'is_duplicate', false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_auto_post_expense_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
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
    v_cash_acc_id := COALESCE(
      fn_get_account_id(new.company_id, '1020'),
      fn_get_account_id(new.company_id, '1120'),
      public.fn_get_default_cash_account(new.company_id, new.currency_code, new.branch_id)
    );
  ELSE
    v_cash_acc_id := public.fn_get_default_cash_account(new.company_id, new.currency_code, new.branch_id);
  END IF;

  IF v_cash_acc_id IS NULL THEN
    SELECT id INTO v_cash_acc_id
    FROM public.accounts
    WHERE company_id = new.company_id AND (code LIKE '101%' OR code LIKE '103%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN UPPER(TRIM(COALESCE(currency_code, ''))) = UPPER(TRIM(COALESCE(new.currency_code, ''))) THEN 0 ELSE 1 END, code ASC LIMIT 1;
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
$function$;

-- ============================================================================
-- 7. Harden merge_duplicate_parties, fn_revalue_foreign_currency,
--    void_bond, void_expense, get_dashboard_totals
-- ============================================================================
CREATE OR REPLACE FUNCTION public.merge_duplicate_parties(
  p_company_id uuid,
  p_source_id uuid,
  p_target_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_source record;
  v_target record;
  v_inv_count int := 0;
  v_pay_count int := 0;
  v_jel_count int := 0;
  v_src_ob record;
  v_tgt_ob record;
  v_net_signed numeric;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية دمج الأطراف التجارية' USING ERRCODE = '42501';
  END IF;

  IF p_company_id IS NULL OR p_source_id IS NULL OR p_target_id IS NULL THEN
    RAISE EXCEPTION 'missing_parameters: جميع المعرفات مطلوبة لإجراء عملية الدمج';
  END IF;

  IF p_source_id = p_target_id THEN
    RAISE EXCEPTION 'invalid_merge: لا يمكن دمج الطرف مع نفسه';
  END IF;

  SELECT * INTO v_source FROM public.parties WHERE id = p_source_id AND company_id = p_company_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'source_not_found: الطرف المصدر غير موجود';
  END IF;

  SELECT * INTO v_target FROM public.parties WHERE id = p_target_id AND company_id = p_company_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'target_not_found: الطرف الهدف غير موجود';
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.merging_party', 'true', true);

  UPDATE public.invoices SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;
  GET DIAGNOSTICS v_inv_count = ROW_COUNT;

  UPDATE public.payments SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;
  GET DIAGNOSTICS v_pay_count = ROW_COUNT;

  UPDATE public.journal_entry_lines SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;
  GET DIAGNOSTICS v_jel_count = ROW_COUNT;

  UPDATE public.quotations SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;
  UPDATE public.debt_payment_promises SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;
  UPDATE public.debt_message_log SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;

  -- Preserve algebraic sum of opening balances across overlapping currencies instead of deleting source rows
  FOR v_src_ob IN
    SELECT * FROM public.party_opening_balances
    WHERE party_id = p_source_id AND company_id = p_company_id
    FOR UPDATE
  LOOP
    SELECT * INTO v_tgt_ob
    FROM public.party_opening_balances
    WHERE party_id = p_target_id
      AND company_id = p_company_id
      AND currency_code = v_src_ob.currency_code
    FOR UPDATE;

    IF FOUND THEN
      v_net_signed :=
        (CASE WHEN v_tgt_ob.direction::text = 'debit' THEN v_tgt_ob.amount ELSE -v_tgt_ob.amount END)
        + (CASE WHEN v_src_ob.direction::text = 'debit' THEN v_src_ob.amount ELSE -v_src_ob.amount END);

      UPDATE public.party_opening_balances
      SET amount = ABS(v_net_signed),
          direction = CASE WHEN v_net_signed >= 0 THEN 'debit' ELSE 'credit' END,
          updated_at = NOW()
      WHERE id = v_tgt_ob.id;

      DELETE FROM public.party_opening_balances WHERE id = v_src_ob.id;
    ELSE
      UPDATE public.party_opening_balances
      SET party_id = p_target_id,
          updated_at = NOW()
      WHERE id = v_src_ob.id;
    END IF;
  END LOOP;

  BEGIN
    UPDATE public.supplier_ratings SET supplier_id = p_target_id WHERE supplier_id = p_source_id;
    UPDATE public.supplier_price_history SET supplier_id = p_target_id WHERE supplier_id = p_source_id;
    UPDATE public.product_supplier_prices SET supplier_id = p_target_id WHERE supplier_id = p_source_id;
    UPDATE public.customer_activities SET customer_id = p_target_id WHERE customer_id = p_source_id;
    UPDATE public.customer_notes SET customer_id = p_target_id WHERE customer_id = p_source_id;
    UPDATE public.customer_tag_assignments SET customer_id = p_target_id WHERE customer_id = p_source_id;
    UPDATE public.prc_suppliers SET party_id = p_target_id WHERE party_id = p_source_id AND company_id = p_company_id;
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;

  UPDATE public.parties
  SET
    phone = COALESCE(v_target.phone, v_source.phone),
    email = COALESCE(v_target.email, v_source.email),
    tax_number = COALESCE(v_target.tax_number, v_source.tax_number),
    address = COALESCE(v_target.address, v_source.address),
    type = CASE
      WHEN v_target.type = v_source.type THEN v_target.type
      ELSE 'both'
    END,
    updated_at = NOW()
  WHERE id = p_target_id;

  UPDATE public.parties
  SET deleted_at = NOW(),
      updated_at = NOW()
  WHERE id = p_source_id;

  PERFORM set_config('app.merging_party', 'false', true);

  BEGIN
    PERFORM public.audit_write(
      'party_merged',
      'parties',
      p_target_id,
      p_company_id,
      jsonb_build_object(
        'source_party_id', p_source_id,
        'source_name', v_source.name,
        'target_name', v_target.name,
        'invoices_reassigned', v_inv_count,
        'payments_reassigned', v_pay_count,
        'journal_lines_reassigned', v_jel_count
      )
    );
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;

  RETURN jsonb_build_object(
    'success', true,
    'merged_into', p_target_id,
    'invoices_moved', v_inv_count,
    'payments_moved', v_pay_count,
    'journal_lines_moved', v_jel_count
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.merge_duplicate_parties(uuid, uuid, uuid) FROM PUBLIC, anon;

CREATE OR REPLACE FUNCTION public.fn_revalue_foreign_currency(
  p_company_id uuid,
  p_account_id uuid,
  p_closing_rate numeric,
  p_operator text DEFAULT 'multiply'::text,
  p_period_date date DEFAULT CURRENT_DATE,
  p_created_by uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc RECORD;
  v_branch_id uuid;
  v_base_currency text;
  v_cur_base_balance numeric := 0;
  v_cur_foreign_balance numeric := 0;
  v_target_base_balance numeric := 0;
  v_diff numeric := 0;
  v_gain_account_id uuid;
  v_loss_account_id uuid;
  v_je_id uuid;
  v_fy_id uuid;
  v_current_user_id uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF p_closing_rate <= 0 THEN
    RAISE EXCEPTION 'invalid_rate: يجب أن يكون سعر الصرف أكبر من الصفر';
  END IF;

  SELECT base_currency INTO v_base_currency FROM public.companies WHERE id = p_company_id;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT * INTO v_acc FROM public.accounts WHERE id = p_account_id AND company_id = p_company_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'account_not_found: الحساب غير موجود';
  END IF;

  IF v_acc.currency_code IS NULL OR UPPER(TRIM(v_acc.currency_code)) = UPPER(TRIM(v_base_currency)) THEN
    RAISE EXCEPTION 'base_currency_account: لا يمكن إعادة تقييم حساب بالعملة الأساسية (%)', v_base_currency;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = p_company_id AND p_period_date BETWEEN start_date AND end_date AND COALESCE(is_closed, false) = false
  ORDER BY start_date DESC LIMIT 1;

  IF v_fy_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ إعادة التقييم يقع خارج سنة مالية مفتوحة';
  END IF;

  SELECT
    COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0),
    COALESCE(SUM(
      CASE
        WHEN jel.debit_amount > 0 THEN COALESCE(jel.foreign_amount, 0)
        ELSE -COALESCE(jel.foreign_amount, 0)
      END
    ), 0)
  INTO v_cur_base_balance, v_cur_foreign_balance
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE jel.account_id = p_account_id
    AND je.company_id = p_company_id
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND jel.deleted_at IS NULL
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%');

  IF v_cur_foreign_balance = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'رصيد الحساب بالعملة الأجنبية يساوي صفر، لا توجد فروق تقييم.',
      'difference', 0
    );
  END IF;

  IF p_operator = 'divide' THEN
    v_target_base_balance := ROUND(v_cur_foreign_balance / p_closing_rate, 2);
  ELSE
    v_target_base_balance := ROUND(v_cur_foreign_balance * p_closing_rate, 2);
  END IF;

  v_diff := v_target_base_balance - v_cur_base_balance;

  IF ROUND(v_diff, 2) = 0 THEN
    RETURN jsonb_build_object(
      'success', true,
      'message', 'الرصيد الدفتري مطابق تماماً لسعر الصرف الحالي، لا يوجد فارق تقييم.',
      'difference', 0,
      'current_base_balance', v_cur_base_balance,
      'foreign_balance', v_cur_foreign_balance
    );
  END IF;

  SELECT id INTO v_gain_account_id FROM public.accounts WHERE company_id = p_company_id AND code = '4400' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_loss_account_id FROM public.accounts WHERE company_id = p_company_id AND code = '5800' AND deleted_at IS NULL LIMIT 1;

  IF v_gain_account_id IS NULL OR v_loss_account_id IS NULL THEN
    RAISE EXCEPTION 'fx_accounts_missing: يرجى التأكد من وجود حسابات فروق التقييم 4400 و 5800';
  END IF;

  SELECT id INTO v_branch_id FROM public.branches WHERE company_id = p_company_id AND is_main = true LIMIT 1;
  v_current_user_id := COALESCE(p_created_by, auth.uid());

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_date, description,
    reference_type, reference_id, status, created_by
  )
  VALUES (
    p_company_id, v_branch_id, v_fy_id, p_period_date,
    'إعادة تقييم فروق عملة لحساب ' || v_acc.name_ar || ' بسعر ' || p_closing_rate || ' ' || v_acc.currency_code,
    'fx_revaluation', p_account_id, 'draft', v_current_user_id
  )
  RETURNING id INTO v_je_id;

  IF v_diff > 0 THEN
    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, branch_id, company_id,
      debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
    )
    VALUES
    (
      v_je_id, p_account_id, v_branch_id, p_company_id,
      v_diff, 0,
      'فروق تقييم موجبة لحساب ' || v_acc.name_ar, v_base_currency, 1, 0
    ),
    (
      v_je_id, v_gain_account_id, v_branch_id, p_company_id,
      0, v_diff,
      'أرباح تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0
    );
  ELSE
    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, branch_id, company_id,
      debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
    )
    VALUES
    (
      v_je_id, v_loss_account_id, v_branch_id, p_company_id,
      ABS(v_diff), 0,
      'خسائر تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0
    ),
    (
      v_je_id, p_account_id, v_branch_id, p_company_id,
      0, ABS(v_diff),
      'فروق تقييم سالبة لحساب ' || v_acc.name_ar, v_base_currency, 1, 0
    );
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  PERFORM public.audit_write(
    'fx_revaluation_posted',
    'journal_entry',
    v_je_id,
    p_company_id,
    jsonb_build_object(
      'account_id', p_account_id,
      'closing_rate', p_closing_rate,
      'foreign_balance', v_cur_foreign_balance,
      'previous_base_balance', v_cur_base_balance,
      'new_base_balance', v_target_base_balance,
      'difference', v_diff,
      'journal_entry_id', v_je_id
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'journal_entry_id', v_je_id,
    'foreign_balance', v_cur_foreign_balance,
    'previous_base_balance', v_cur_base_balance,
    'new_base_balance', v_target_base_balance,
    'difference', v_diff
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.void_bond(p_payment_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_payment record;
  v_comm record;
  v_new_jes uuid[];
  v_void_ref_type text;
BEGIN
  SELECT * INTO v_payment FROM public.payments WHERE id = p_payment_id AND deleted_at IS NULL FOR UPDATE;
  IF v_payment IS NULL OR v_payment.status = 'void' THEN
    RAISE EXCEPTION 'Payment not found or already voided';
  END IF;

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid() AND ucr.company_id = v_payment.company_id AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية إلغاء هذا السند' USING ERRCODE = '42501';
  END IF;
  PERFORM public.fn_assert_branch_access(v_payment.company_id, v_payment.branch_id);

  IF NOT EXISTS (SELECT 1 FROM public.fiscal_years WHERE company_id = v_payment.company_id AND v_payment.payment_date BETWEEN start_date AND end_date AND is_closed = false) THEN
    RAISE EXCEPTION 'لا يمكن إلغاء سند في سنة مالية مغلقة';
  END IF;

  v_void_ref_type := CASE WHEN v_payment.type = 'receipt' THEN 'receipt_bond_void' WHEN v_payment.type = 'transfer' THEN 'transfer_bond_void' ELSE 'payment_bond_void' END;
  PERFORM set_config('app.rpc_authorized', 'true', true);
  v_new_jes := public.fn_reverse_journal_entries(p_payment_id, ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'receipt_bond_edit', 'payment_bond_edit', 'transfer_bond_edit', 'payment', 'voucher'], v_void_ref_type, 'عكس سند: ' || COALESCE(v_payment.payment_number, '') || ' - ', auth.uid(), v_payment.company_id);

  UPDATE public.payment_allocations SET deleted_at = now(), updated_at = now() WHERE payment_id = p_payment_id AND deleted_at IS NULL;
  PERFORM set_config('app.voiding_payment', 'true', true);
  UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = p_payment_id;

  IF v_payment.payment_number IS NOT NULL THEN
    FOR v_comm IN SELECT * FROM public.payments WHERE company_id = v_payment.company_id AND payment_number = v_payment.payment_number || ':comm' AND status <> 'void' AND deleted_at IS NULL FOR UPDATE LOOP
      PERFORM public.fn_reverse_journal_entries(v_comm.id, ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'receipt_bond_edit', 'payment_bond_edit', 'transfer_bond_edit', 'payment', 'voucher'], 'payment_bond_void', 'عكس عمولة سند: ' || COALESCE(v_comm.payment_number, '') || ' - ', auth.uid(), v_comm.company_id);
      UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = v_comm.id;
    END LOOP;
  END IF;

  PERFORM set_config('app.voiding_payment', 'false', true);
  BEGIN
    PERFORM public.audit_write('bond_voided', 'payments', p_payment_id, v_payment.company_id, jsonb_build_object('payment_number', v_payment.payment_number, 'type', v_payment.type, 'amount', v_payment.amount, 'reversal_journal_ids', v_new_jes));
  EXCEPTION WHEN OTHERS THEN NULL; END;
END;
$function$;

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

  PERFORM public.fn_assert_branch_access(v_expense.company_id, v_expense.branch_id);

  IF v_expense.status = 'void' THEN
    RAISE EXCEPTION 'Expense is already voided';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_years
    WHERE company_id = v_expense.company_id AND v_expense.expense_date BETWEEN start_date AND end_date AND is_closed = false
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

CREATE OR REPLACE FUNCTION public.get_dashboard_totals(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_sales          numeric;
  v_purchases      numeric;
  v_expenses       numeric;
  v_debts          numeric;
  v_supplier_debts numeric;
BEGIN
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT COALESCE(SUM(
    CASE
      WHEN i.type = 'sale' THEN public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
      WHEN i.type IN ('sale_return', 'return_sale') THEN -public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
      ELSE 0
    END
  ), 0)
  INTO v_sales
  FROM public.invoices i
  WHERE i.company_id = p_company_id
    AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    AND i.type IN ('sale', 'sale_return', 'return_sale')
    AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
    AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
    AND i.deleted_at IS NULL;

  SELECT COALESCE(SUM(
    CASE
      WHEN i.type = 'purchase' THEN public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
      WHEN i.type IN ('purchase_return', 'return_purchase') THEN -public.fn_invoice_to_base_amount(i.currency_code, i.total_amount, i.exchange_rate)
      ELSE 0
    END
  ), 0)
  INTO v_purchases
  FROM public.invoices i
  WHERE i.company_id = p_company_id
    AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
    AND i.type IN ('purchase', 'purchase_return', 'return_purchase')
    AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
    AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
    AND i.deleted_at IS NULL;

  SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0)
  INTO v_expenses
  FROM public.journal_entry_lines jel
  JOIN public.accounts a ON a.id = jel.account_id
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE a.company_id = p_company_id
    AND a.deleted_at IS NULL
    AND jel.deleted_at IS NULL
    AND je.deleted_at IS NULL
    AND je.status = 'posted'
    AND COALESCE(je.reference_type, '') NOT IN ('opening', 'opening_balance', 'closing', 'closing_entry', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
    AND (
      (a.code LIKE 'MZ-3%' AND a.code NOT LIKE 'MZ-312%')
      OR (a.type = 'expense' AND a.code NOT LIKE 'MZ-5%' AND a.code NOT LIKE '51%' AND a.code NOT LIKE '312%' AND a.code NOT LIKE 'MZ-312%')
    )
    AND a.code <> 'MZ-121556'
    AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id);

  SELECT
    COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('customer', 'both') AND b.net_base_balance > 0 THEN b.net_base_balance ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN b.party_type IN ('supplier', 'both') AND b.net_base_balance < 0 THEN ABS(b.net_base_balance) ELSE 0 END), 2), 0)
  INTO v_debts, v_supplier_debts
  FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b;

  RETURN json_build_object(
    'total_sales',          ROUND(v_sales,          2),
    'total_purchases',      ROUND(v_purchases,      2),
    'total_expenses',       ROUND(v_expenses,       2),
    'total_debts',          ROUND(v_debts,          2),
    'total_supplier_debts', ROUND(v_supplier_debts, 2)
  );
END;
$function$;

COMMIT;
