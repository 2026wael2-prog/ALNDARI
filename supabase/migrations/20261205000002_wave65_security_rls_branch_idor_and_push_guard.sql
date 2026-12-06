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
