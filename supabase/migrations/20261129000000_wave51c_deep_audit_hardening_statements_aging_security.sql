-- =============================================================================
-- Wave 51c: Deep Audit Hardening (Statements, Aging, Task Queue, Security & Branch Parity)
-- =============================================================================

-- 1. Harden & Unify get_customer_credit_analytics_v1 (Close anon bypass + branch-scoped canonical balances)
CREATE OR REPLACE FUNCTION public.get_customer_credit_analytics_v1(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_currency text DEFAULT 'SAR'::text,
  p_period_days integer DEFAULT 90
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_currency text := UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'SAR'));
  v_other_currency text := CASE WHEN UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'SAR')) = 'SAR' THEN 'YER' ELSE 'SAR' END;
  v_period_days integer := GREATEST(7, LEAST(COALESCE(p_period_days, 90), 730));
  v_period_start date := CURRENT_DATE - GREATEST(7, LEAST(COALESCE(p_period_days, 90), 730));
  v_year_start date := CURRENT_DATE - 365;
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  WITH base_parties AS (
    SELECT
      p.id AS party_id,
      p.name,
      p.phone,
      COALESCE(p.status, 'active') AS status,
      p.type AS party_type,
      pc.name AS category_name,
      COALESCE(p.credit_limit, 0)::numeric AS credit_limit,
      COALESCE(NULLIF(p.payment_terms_days, 0), 30)::integer AS payment_terms_days,
      COALESCE(p.customer_since, p.created_at::date) AS customer_since
    FROM public.parties p
    LEFT JOIN public.party_categories pc ON pc.id = p.category_id
    WHERE p.company_id = p_company_id
      AND p.deleted_at IS NULL
      AND p.type IN ('customer', 'both')
      AND (p_branch_id IS NULL OR p.branch_id = p_branch_id OR p.branch_id IS NULL)
  ),
  curr_balances AS (
    SELECT
      cb.party_id,
      SUM(CASE WHEN cb.currency_code = v_currency THEN COALESCE(cb.currency_balance, 0) ELSE 0 END)::numeric AS balance,
      SUM(CASE WHEN cb.currency_code = v_other_currency THEN COALESCE(cb.currency_balance, 0) ELSE 0 END)::numeric AS other_balance
    FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
    GROUP BY cb.party_id
  ),
  party_ledger AS (
    SELECT
      bp.*,
      ROUND(COALESCE(cb.balance, 0), 2) AS balance,
      ROUND(COALESCE(cb.other_balance, 0), 2) AS other_balance
    FROM base_parties bp
    LEFT JOIN curr_balances cb ON cb.party_id = bp.party_id
  ),
  curr_invoices AS (
    SELECT
      i.id,
      i.party_id,
      i.type,
      i.payment_method,
      i.issue_date,
      COALESCE(
        i.due_date,
        (i.issue_date + make_interval(days => pl.payment_terms_days))::date
      ) AS effective_due_date,
      COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0)::numeric AS doc_amount,
      i.created_at,
      pl.balance AS party_balance
    FROM public.invoices i
    JOIN party_ledger pl ON pl.party_id = i.party_id
    WHERE i.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND i.status NOT IN ('void', 'draft')
      AND i.type IN ('sale', 'return_sale')
      AND UPPER(COALESCE(i.currency_code, 'SAR')) = v_currency
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id OR i.branch_id IS NULL)
  ),
  fifo_ranked AS (
    SELECT
      ci.party_id,
      ci.issue_date,
      ci.effective_due_date,
      ci.doc_amount,
      ci.party_balance,
      SUM(ci.doc_amount) OVER (
        PARTITION BY ci.party_id
        ORDER BY ci.issue_date DESC, ci.created_at DESC, ci.id DESC
      ) AS cum_doc
    FROM curr_invoices ci
    WHERE ci.type = 'sale'
      AND ci.party_balance > 0.01
      AND ci.doc_amount > 0
  ),
  fifo_slices AS (
    SELECT
      fr.party_id,
      fr.issue_date,
      GREATEST(0, (CURRENT_DATE - fr.effective_due_date))::integer AS days_overdue,
      GREATEST(0, LEAST(fr.doc_amount, fr.party_balance - (fr.cum_doc - fr.doc_amount)))::numeric AS slice_amt
    FROM fifo_ranked fr
    WHERE (fr.cum_doc - fr.doc_amount) < fr.party_balance
  ),
  aging_by_party AS (
    SELECT
      fs.party_id,
      ROUND(SUM(CASE WHEN fs.days_overdue = 0 THEN fs.slice_amt ELSE 0 END), 2) AS b_current,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 1 AND 30 THEN fs.slice_amt ELSE 0 END), 2) AS b_1_30,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 31 AND 60 THEN fs.slice_amt ELSE 0 END), 2) AS b_31_60,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 61 AND 90 THEN fs.slice_amt ELSE 0 END), 2) AS b_61_90,
      ROUND(SUM(CASE WHEN fs.days_overdue > 90 THEN fs.slice_amt ELSE 0 END), 2) AS b_90_plus,
      ROUND(SUM(fs.slice_amt), 2) AS allocated_total,
      MIN(fs.issue_date) AS oldest_unpaid_date,
      MAX(fs.days_overdue) AS max_days_overdue
    FROM fifo_slices fs
    WHERE fs.slice_amt > 0.005
    GROUP BY fs.party_id
  ),
  sales_stats_by_party AS (
    SELECT
      ci.party_id,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS sales_12m,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.payment_method = 'credit' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS credit_sales_12m,
      ROUND(SUM(CASE WHEN ci.type = 'return_sale' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS returns_12m,
      COUNT(*) FILTER (WHERE ci.type = 'sale' AND ci.issue_date >= v_year_start)::integer AS invoices_count_12m,
      MAX(ci.issue_date) FILTER (WHERE ci.type = 'sale') AS last_invoice_date,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.issue_date >= v_period_start THEN ci.doc_amount ELSE 0 END), 2) AS period_total_sales,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.payment_method = 'credit' AND ci.issue_date >= v_period_start THEN ci.doc_amount ELSE 0 END), 2) AS period_credit_sales
    FROM curr_invoices ci
    GROUP BY ci.party_id
  ),
  receipts_by_party AS (
    SELECT
      pm.party_id,
      ROUND(SUM(CASE WHEN pm.payment_date >= v_year_start THEN COALESCE(pm.amount, 0) ELSE 0 END), 2) AS collections_12m,
      ROUND(SUM(CASE WHEN pm.payment_date >= v_period_start THEN COALESCE(pm.amount, 0) ELSE 0 END), 2) AS period_collections,
      MAX(pm.payment_date) AS last_payment_date,
      (ARRAY_AGG(COALESCE(pm.amount, 0) ORDER BY pm.payment_date DESC, pm.created_at DESC))[1]::numeric AS last_payment_amount
    FROM public.payments pm
    JOIN party_ledger pl ON pl.party_id = pm.party_id
    WHERE pm.company_id = p_company_id
      AND pm.deleted_at IS NULL
      AND pm.status NOT IN ('void', 'draft')
      AND pm.type = 'receipt'
      AND UPPER(COALESCE(pm.currency_code, 'SAR')) = v_currency
      AND (p_branch_id IS NULL OR pm.branch_id = p_branch_id OR pm.branch_id IS NULL)
    GROUP BY pm.party_id
  ),
  promises_by_party AS (
    SELECT DISTINCT ON (ca.customer_id)
      ca.customer_id AS party_id,
      ca.scheduled_at::date AS next_promise_date,
      ca.subject AS next_promise_subject,
      ca.status AS next_promise_status
    FROM public.customer_activities ca
    WHERE ca.company_id = p_company_id
      AND ca.status IN ('pending', 'overdue')
    ORDER BY ca.customer_id, ca.scheduled_at ASC NULLS LAST
  ),
  enriched_customers AS (
    SELECT
      pl.party_id,
      pl.name,
      pl.phone,
      pl.status,
      pl.party_type,
      pl.category_name,
      pl.credit_limit,
      pl.payment_terms_days,
      pl.customer_since,
      pl.balance,
      pl.other_balance AS other_currency_balance,
      v_other_currency AS other_currency_code,
      COALESCE(ag.b_current, 0)::numeric AS aging_current,
      COALESCE(ag.b_1_30, 0)::numeric AS aging_1_30,
      COALESCE(ag.b_31_60, 0)::numeric AS aging_31_60,
      COALESCE(ag.b_61_90, 0)::numeric AS aging_61_90,
      ROUND(
        COALESCE(ag.b_90_plus, 0) +
        CASE
          WHEN pl.balance > 0.01 THEN GREATEST(0, pl.balance - COALESCE(ag.allocated_total, 0))
          ELSE 0
        END,
        2
      ) AS aging_90_plus,
      ag.oldest_unpaid_date,
      CASE
        WHEN pl.balance <= 0.01 THEN 0
        WHEN (pl.balance - COALESCE(ag.allocated_total, 0)) > 0.01 THEN GREATEST(COALESCE(ag.max_days_overdue, 0), 91)
        ELSE COALESCE(ag.max_days_overdue, 0)
      END::integer AS max_days_overdue,
      COALESCE(ss.sales_12m, 0)::numeric AS sales_12m,
      COALESCE(ss.credit_sales_12m, 0)::numeric AS credit_sales_12m,
      COALESCE(ss.returns_12m, 0)::numeric AS returns_12m,
      COALESCE(ss.invoices_count_12m, 0)::integer AS invoices_count_12m,
      ss.last_invoice_date,
      COALESCE(ss.period_total_sales, 0)::numeric AS period_total_sales,
      COALESCE(ss.period_credit_sales, 0)::numeric AS period_credit_sales,
      COALESCE(rp.collections_12m, 0)::numeric AS collections_12m,
      COALESCE(rp.period_collections, 0)::numeric AS period_collections,
      rp.last_payment_date,
      COALESCE(rp.last_payment_amount, 0)::numeric AS last_payment_amount,
      CASE
        WHEN rp.last_payment_date IS NOT NULL THEN GREATEST(0, (CURRENT_DATE - rp.last_payment_date)::integer)
        ELSE NULL
      END AS days_since_last_payment,
      pr.next_promise_date,
      pr.next_promise_subject,
      pr.next_promise_status
    FROM party_ledger pl
    LEFT JOIN aging_by_party ag ON ag.party_id = pl.party_id
    LEFT JOIN sales_stats_by_party ss ON ss.party_id = pl.party_id
    LEFT JOIN receipts_by_party rp ON rp.party_id = pl.party_id
    LEFT JOIN promises_by_party pr ON pr.party_id = pl.party_id
  ),
  top5_debt AS (
    SELECT COALESCE(SUM(ec.balance), 0)::numeric AS top5_sum
    FROM (
      SELECT balance
      FROM enriched_customers
      WHERE balance > 0.01
      ORDER BY balance DESC
      LIMIT 5
    ) ec
  ),
  portfolio_agg AS (
    SELECT
      COUNT(*)::integer AS total_customers,
      COUNT(*) FILTER (WHERE balance > 0.01)::integer AS debtors_count,
      COUNT(*) FILTER (WHERE balance < -0.01)::integer AS creditors_count,
      COUNT(*) FILTER (WHERE ABS(balance) <= 0.01)::integer AS settled_count,
      ROUND(COALESCE(SUM(CASE WHEN balance > 0.01 THEN balance ELSE 0 END), 0), 2) AS total_receivable,
      ROUND(COALESCE(SUM(CASE WHEN balance < -0.01 THEN ABS(balance) ELSE 0 END), 0), 2) AS total_credit_balance,
      ROUND(COALESCE(SUM(aging_current), 0), 2) AS sum_current,
      ROUND(COALESCE(SUM(aging_1_30), 0), 2) AS sum_1_30,
      ROUND(COALESCE(SUM(aging_31_60), 0), 2) AS sum_31_60,
      ROUND(COALESCE(SUM(aging_61_90), 0), 2) AS sum_61_90,
      ROUND(COALESCE(SUM(aging_90_plus), 0), 2) AS sum_90_plus,
      COUNT(*) FILTER (WHERE aging_current > 0.01)::integer AS count_current,
      COUNT(*) FILTER (WHERE aging_1_30 > 0.01)::integer AS count_1_30,
      COUNT(*) FILTER (WHERE aging_31_60 > 0.01)::integer AS count_31_60,
      COUNT(*) FILTER (WHERE aging_61_90 > 0.01)::integer AS count_61_90,
      COUNT(*) FILTER (WHERE aging_90_plus > 0.01)::integer AS count_90_plus,
      ROUND(COALESCE(SUM(period_total_sales), 0), 2) AS period_total_sales,
      ROUND(COALESCE(SUM(period_credit_sales), 0), 2) AS period_credit_sales,
      ROUND(COALESCE(SUM(period_collections), 0), 2) AS period_collections,
      COUNT(*) FILTER (WHERE credit_limit > 0 AND balance > credit_limit)::integer AS over_limit_count,
      ROUND(COALESCE(SUM(CASE WHEN credit_limit > 0 AND balance > credit_limit THEN (balance - credit_limit) ELSE 0 END), 0), 2) AS over_limit_amount
    FROM enriched_customers
  )
  SELECT jsonb_build_object(
    'currency', v_currency,
    'other_currency', v_other_currency,
    'period_days', v_period_days,
    'generated_at', NOW(),
    'summary', (
      SELECT jsonb_build_object(
        'total_customers', pa.total_customers,
        'debtors_count', pa.debtors_count,
        'creditors_count', pa.creditors_count,
        'settled_count', pa.settled_count,
        'total_receivable', pa.total_receivable,
        'total_credit_balance', pa.total_credit_balance,
        'total_overdue', ROUND(pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus, 2),
        'overdue_percent', CASE
          WHEN pa.total_receivable > 0.01
            THEN ROUND(((pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus) / pa.total_receivable) * 100, 1)
          ELSE 0
        END,
        'period_total_sales', pa.period_total_sales,
        'period_credit_sales', pa.period_credit_sales,
        'period_collections', pa.period_collections,
        'dso_days', CASE
          WHEN pa.period_credit_sales > 0.01
            THEN ROUND((pa.total_receivable / pa.period_credit_sales) * v_period_days, 1)
          WHEN pa.period_total_sales > 0.01
            THEN ROUND((pa.total_receivable / pa.period_total_sales) * v_period_days, 1)
          ELSE 0
        END,
        'cei_percent', CASE
          WHEN (pa.period_collections + (pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus)) > 0.01
            THEN ROUND(
              LEAST(
                100,
                (pa.period_collections / (pa.period_collections + (pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus))) * 100
              ),
              1
            )
          ELSE 100
        END,
        'over_limit_count', pa.over_limit_count,
        'over_limit_amount', pa.over_limit_amount,
        'concentration_top5_percent', CASE
          WHEN pa.total_receivable > 0.01
            THEN ROUND((t5.top5_sum / pa.total_receivable) * 100, 1)
          ELSE 0
        END,
        'ecl_provision', ROUND(
          pa.sum_current * 0.005 +
          pa.sum_1_30 * 0.02 +
          pa.sum_31_60 * 0.08 +
          pa.sum_61_90 * 0.25 +
          pa.sum_90_plus * 0.60,
          2
        ),
        'aging', jsonb_build_object(
          'current', pa.sum_current,
          'd1_30', pa.sum_1_30,
          'd31_60', pa.sum_31_60,
          'd61_90', pa.sum_61_90,
          'd90_plus', pa.sum_90_plus,
          'count_current', pa.count_current,
          'count_1_30', pa.count_1_30,
          'count_31_60', pa.count_31_60,
          'count_61_90', pa.count_61_90,
          'count_90_plus', pa.count_90_plus
        )
      )
      FROM portfolio_agg pa
      CROSS JOIN top5_debt t5
    ),
    'customers', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'party_id', ec.party_id,
          'name', ec.name,
          'phone', ec.phone,
          'status', ec.status,
          'party_type', ec.party_type,
          'category_name', ec.category_name,
          'credit_limit', ec.credit_limit,
          'payment_terms_days', ec.payment_terms_days,
          'customer_since', ec.customer_since,
          'balance', ec.balance,
          'other_currency_balance', ec.other_currency_balance,
          'other_currency_code', ec.other_currency_code,
          'aging_current', ec.aging_current,
          'aging_1_30', ec.aging_1_30,
          'aging_31_60', ec.aging_31_60,
          'aging_61_90', ec.aging_61_90,
          'aging_90_plus', ec.aging_90_plus,
          'overdue_amount', ROUND(ec.aging_1_30 + ec.aging_31_60 + ec.aging_61_90 + ec.aging_90_plus, 2),
          'oldest_unpaid_date', ec.oldest_unpaid_date,
          'max_days_overdue', ec.max_days_overdue,
          'sales_12m', ec.sales_12m,
          'credit_sales_12m', ec.credit_sales_12m,
          'returns_12m', ec.returns_12m,
          'invoices_count_12m', ec.invoices_count_12m,
          'last_invoice_date', ec.last_invoice_date,
          'collections_12m', ec.collections_12m,
          'last_payment_date', ec.last_payment_date,
          'last_payment_amount', ec.last_payment_amount,
          'days_since_last_payment', ec.days_since_last_payment,
          'next_promise_date', ec.next_promise_date,
          'next_promise_subject', ec.next_promise_subject,
          'next_promise_status', ec.next_promise_status
        )
        ORDER BY
          CASE WHEN ec.balance > 0.01 THEN 0 ELSE 1 END ASC,
          (ec.aging_90_plus * 3 + ec.aging_61_90 * 2 + ec.aging_31_60 * 1.5 + ec.balance) DESC,
          ec.sales_12m DESC,
          ec.name ASC
      )
      FROM enriched_customers ec
      WHERE ABS(ec.balance) > 0.01
         OR ec.sales_12m > 0.01
         OR ec.credit_limit > 0
         OR ec.next_promise_date IS NOT NULL
    ), '[]'::jsonb)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

-- 2. Align get_party_statement currency extraction with canonical ledger engine
CREATE OR REPLACE FUNCTION public.get_party_statement(
  p_company_id uuid,
  p_party_id uuid,
  p_from_date date DEFAULT NULL::date,
  p_to_date date DEFAULT NULL::date,
  p_currency_code text DEFAULT NULL::text
)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_movements json;
  v_party_type text;
  v_party_branch uuid;
  v_base_currency text;
  v_filter_currency text := NULLIF(UPPER(TRIM(COALESCE(p_currency_code, ''))), '');
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  SELECT type, branch_id INTO v_party_type, v_party_branch
  FROM public.parties
  WHERE id = p_party_id AND company_id = p_company_id AND deleted_at IS NULL;

  IF v_party_type IS NULL THEN
    RETURN '[]'::json;
  END IF;

  PERFORM public.fn_assert_branch_access(p_company_id, v_party_branch);

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies
  WHERE id = p_company_id;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.entry_date, t.is_bf DESC, t.created_at, t.line_id), '[]'::json)
  INTO v_movements
  FROM (
    SELECT
      sub.line_id, sub.entry_date, sub.created_at, sub.is_bf, sub.ref, sub.operation_type,
      sub.description, sub.type, sub.debit, sub.credit, sub.currency,
      sub.debit_base, sub.credit_base, sub.reference_id, sub.reference_type,
      sub.payment_status, sub.paid_amount, sub.remaining_amount, sub.items_count,
      sub.payment_method,
      SUM(CASE WHEN v_party_type = 'supplier' THEN sub.credit - sub.debit ELSE sub.debit - sub.credit END)
        OVER (PARTITION BY sub.currency ORDER BY sub.entry_date, sub.is_bf DESC, sub.created_at, sub.line_id ROWS UNBOUNDED PRECEDING) AS balance
    FROM (
      -- Brought-forward before p_from_date (strictly partitioned by currency)
      SELECT
        'BF-' || ob_prev.currency AS line_id,
        p_from_date AS entry_date,
        (p_from_date::text || ' 00:00:00+00')::timestamptz AS created_at,
        1 AS is_bf,
        'رصيد سابق' AS ref,
        'رصيد ما قبل الفترة' AS operation_type,
        'رصيد مرحل من الفترة السابقة' AS description,
        'brought_forward' AS type,
        ob_prev.debit, ob_prev.credit, ob_prev.currency,
        ob_prev.debit_base, ob_prev.credit_base,
        NULL::uuid AS reference_id,
        'brought_forward' AS reference_type,
        'posted' AS payment_status,
        0::numeric AS paid_amount,
        0::numeric AS remaining_amount,
        0::bigint AS items_count,
        'credit'::text AS payment_method
      FROM (
        SELECT
          prior_raw.currency,
          GREATEST(SUM(prior_raw.debit - prior_raw.credit), 0) AS debit,
          GREATEST(SUM(prior_raw.credit - prior_raw.debit), 0) AS credit,
          GREATEST(SUM(prior_raw.debit_base - prior_raw.credit_base), 0) AS debit_base,
          GREATEST(SUM(prior_raw.credit_base - prior_raw.debit_base), 0) AS credit_base
        FROM (
          SELECT
            UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS currency,
            CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE 0 END AS debit,
            CASE WHEN ob.direction = 'credit' THEN ob.amount ELSE 0 END AS credit,
            CASE WHEN ob.direction = 'debit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS debit_base,
            CASE WHEN ob.direction = 'credit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS credit_base
          FROM public.party_opening_balances ob
          WHERE ob.company_id = p_company_id
            AND ob.party_id = p_party_id
            AND (p_from_date IS NOT NULL AND ob.entry_date < p_from_date)
            AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_filter_currency)
            AND public.fn_is_branch_scoped_row_allowed(ob.company_id, ob.branch_id)

          UNION ALL

          SELECT
            UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS currency,
            CASE
              WHEN jel.debit_amount <= 0 THEN 0::numeric
              WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.debit_amount
              WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
              WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount, jel.exchange_rate)
              ELSE jel.debit_amount
            END AS debit,
            CASE
              WHEN jel.credit_amount <= 0 THEN 0::numeric
              WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.credit_amount
              WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
              WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount, jel.exchange_rate)
              ELSE jel.credit_amount
            END AS credit,
            jel.debit_amount AS debit_base,
            jel.credit_amount AS credit_base
          FROM public.journal_entry_lines jel
          JOIN public.journal_entries je ON je.id = jel.journal_entry_id
          JOIN public.accounts a ON a.id = jel.account_id
          WHERE je.company_id = p_company_id
            AND je.status = 'posted'
            AND je.deleted_at IS NULL
            AND jel.deleted_at IS NULL
            AND jel.party_id = p_party_id
            AND a.deleted_at IS NULL
            AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
            AND (a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%' OR a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%')
            AND (p_from_date IS NOT NULL AND je.entry_date < p_from_date)
            AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_filter_currency)
            AND public.fn_is_branch_scoped_row_allowed(je.company_id, COALESCE(jel.branch_id, je.branch_id))
        ) prior_raw
        GROUP BY prior_raw.currency
        HAVING SUM(prior_raw.debit - prior_raw.credit) <> 0
      ) ob_prev
      WHERE p_from_date IS NOT NULL

      UNION ALL

      -- Opening balances within range
      SELECT
        'OB-' || ob.id::text AS line_id,
        ob.entry_date,
        ob.created_at,
        0 AS is_bf,
        'رصيد افتتاحي' AS ref,
        'رصيد افتتاحي' AS operation_type,
        COALESCE(ob.notes, 'رصيد افتتاحي معتمد') AS description,
        'opening_balance' AS type,
        CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE 0 END AS debit,
        CASE WHEN ob.direction = 'credit' THEN ob.amount ELSE 0 END AS credit,
        UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS currency,
        CASE WHEN ob.direction = 'debit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS debit_base,
        CASE WHEN ob.direction = 'credit' THEN public.fn_to_base_amount(ob.currency_code, ob.amount, (SELECT lr.rate_to_base FROM public.exchange_rates lr WHERE lr.company_id = p_company_id AND lr.currency_code = ob.currency_code ORDER BY lr.effective_date DESC, lr.created_at DESC LIMIT 1)) ELSE 0 END AS credit_base,
        NULL::uuid AS reference_id,
        'opening_balance' AS reference_type,
        'posted' AS payment_status,
        0::numeric AS paid_amount,
        0::numeric AS remaining_amount,
        0::bigint AS items_count,
        'credit'::text AS payment_method
      FROM public.party_opening_balances ob
      WHERE ob.company_id = p_company_id
        AND ob.party_id = p_party_id
        AND (p_from_date IS NULL OR ob.entry_date >= p_from_date)
        AND (p_to_date IS NULL OR ob.entry_date <= p_to_date)
        AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_filter_currency)
        AND public.fn_is_branch_scoped_row_allowed(ob.company_id, ob.branch_id)

      UNION ALL

      -- Posted journal lines (strict canonical currency extraction)
      SELECT
        jel.id::text AS line_id,
        je.entry_date,
        jel.created_at,
        0 AS is_bf,
        CASE
          WHEN je.reference_type IN ('sales_invoice', 'invoice') THEN COALESCE(inv.invoice_number, 'INV')
          WHEN je.reference_type = 'purchase_invoice' THEN COALESCE(inv.invoice_number, 'PUR')
          WHEN je.reference_type IN ('payment', 'payment_bond') THEN COALESCE(pay.payment_number, 'PAY')
          WHEN je.reference_type IN ('receipt', 'receipt_bond', 'voucher') THEN COALESCE(pay.payment_number, 'RCV')
          WHEN je.reference_type IN ('sale_return', 'sales_return', 'return_sale') THEN COALESCE(inv.invoice_number, 'RET')
          WHEN je.reference_type IN ('purchase_return', 'return_purchase') THEN COALESCE(inv.invoice_number, 'PRET')
          WHEN je.reference_type = 'expense' THEN 'EXP'
          WHEN je.reference_type = 'settlement' THEN 'SETTLE'
          ELSE COALESCE('JV-' || je.entry_number::text, 'JV')
        END AS ref,
        CASE
          WHEN je.reference_type IN ('sales_invoice', 'invoice') THEN 'فاتورة مبيعات'
          WHEN je.reference_type = 'purchase_invoice' THEN 'فاتورة مشتريات'
          WHEN je.reference_type IN ('payment', 'payment_bond') THEN 'سند صرف'
          WHEN je.reference_type IN ('receipt', 'receipt_bond', 'voucher') THEN 'سند قبض'
          WHEN je.reference_type IN ('sale_return', 'sales_return', 'return_sale') THEN 'مرتجع مبيعات'
          WHEN je.reference_type IN ('purchase_return', 'return_purchase') THEN 'مرتجع مشتريات'
          WHEN je.reference_type = 'expense' THEN 'صرف مصروف'
          WHEN je.reference_type = 'settlement' THEN 'تسوية ومقاصة'
          ELSE 'قيد محاسبي'
        END AS operation_type,
        CASE
          WHEN alloc_meta.allocated_inv_numbers IS NOT NULL THEN
            (CASE WHEN je.reference_type IN ('receipt', 'receipt_bond', 'voucher') THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
            || alloc_meta.allocated_inv_numbers
            || COALESCE(' - سند ' || pay.payment_number, '')
          WHEN pay.notes IS NOT NULL AND TRIM(pay.notes) <> '' THEN
            CASE
              WHEN TRIM(pay.notes) LIKE '%' || COALESCE(pay.payment_number, '') || '%' THEN TRIM(pay.notes)
              ELSE TRIM(pay.notes) || COALESCE(' - سند ' || pay.payment_number, '')
            END
          ELSE COALESCE(jel.description, je.description, 'حركة محاسبية')
        END AS description,
        je.reference_type AS type,
        CASE
          WHEN jel.debit_amount <= 0 THEN 0::numeric
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.debit_amount
          WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
          WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount, jel.exchange_rate)
          ELSE jel.debit_amount
        END AS debit,
        CASE
          WHEN jel.credit_amount <= 0 THEN 0::numeric
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_base_currency THEN jel.credit_amount
          WHEN COALESCE(jel.foreign_amount, 0) <> 0 THEN ABS(jel.foreign_amount)
          WHEN COALESCE(jel.exchange_rate, 0) > 0 THEN public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount, jel.exchange_rate)
          ELSE jel.credit_amount
        END AS credit,
        UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS currency,
        jel.debit_amount AS debit_base,
        jel.credit_amount AS credit_base,
        COALESCE(inv.id, pay.id, je.reference_id, je.id) AS reference_id,
        COALESCE(je.reference_type, 'journal_entry') AS reference_type,
        CASE
          WHEN inv.id IS NOT NULL THEN
            CASE
              WHEN inv.status = 'paid' OR (COALESCE(inv.paid_amount, 0) >= inv.total_amount - 0.01 AND inv.total_amount > 0) THEN 'paid'
              WHEN COALESCE(inv.paid_amount, 0) > 0.005 THEN 'partial'
              WHEN inv.status IN ('void', 'cancelled') THEN 'void'
              ELSE 'unpaid'
            END
          WHEN pay.id IS NOT NULL THEN
            CASE
              WHEN pay.status = 'posted' THEN 'paid'
              WHEN pay.status = 'void' THEN 'void'
              ELSE 'draft'
            END
          ELSE 'posted'
        END AS payment_status,
        CASE
          WHEN inv.id IS NOT NULL AND UPPER(COALESCE(inv.currency_code, v_base_currency)) <> v_base_currency
               AND COALESCE(inv.total_document_amount, 0) > 0 AND COALESCE(inv.total_amount, 0) > 0
            THEN ROUND((COALESCE(inv.paid_amount, 0) / inv.total_amount) * inv.total_document_amount, 2)
          ELSE COALESCE(inv.paid_amount, pay.amount, 0)::numeric
        END AS paid_amount,
        CASE
          WHEN inv.id IS NOT NULL AND UPPER(COALESCE(inv.currency_code, v_base_currency)) <> v_base_currency
               AND COALESCE(inv.total_document_amount, 0) > 0 AND COALESCE(inv.total_amount, 0) > 0
            THEN GREATEST(
              ROUND(inv.total_document_amount - ROUND((COALESCE(inv.paid_amount, 0) / inv.total_amount) * inv.total_document_amount, 2), 2),
              0
            )
          ELSE COALESCE(GREATEST(inv.total_amount - COALESCE(inv.paid_amount, 0), 0), 0)::numeric
        END AS remaining_amount,
        COALESCE(inv_meta.item_count, 0)::bigint AS items_count,
        COALESCE(inv.payment_method, pay.payment_method, 'credit') AS payment_method
      FROM public.journal_entry_lines jel
      JOIN public.journal_entries je ON je.id = jel.journal_entry_id
      JOIN public.accounts a ON a.id = jel.account_id
      LEFT JOIN public.invoices inv
        ON inv.id = je.reference_id
       AND je.reference_type IN ('sales_invoice', 'invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'return_sale', 'purchase_return', 'return_purchase')
      LEFT JOIN public.payments pay
        ON pay.id = je.reference_id
       AND je.reference_type IN ('payment', 'payment_bond', 'receipt', 'receipt_bond', 'voucher')
      LEFT JOIN LATERAL (
        SELECT string_agg(DISTINCT inv_alloc.invoice_number, ', ') AS allocated_inv_numbers
        FROM public.payment_allocations pa
        JOIN public.invoices inv_alloc ON inv_alloc.id = pa.invoice_id
        WHERE pa.payment_id = pay.id
      ) alloc_meta ON true
      LEFT JOIN LATERAL (SELECT COUNT(*) AS item_count FROM public.invoice_items ii WHERE ii.invoice_id = inv.id) inv_meta ON true
      WHERE je.company_id = p_company_id
        AND je.status = 'posted'
        AND je.deleted_at IS NULL
        AND jel.deleted_at IS NULL
        AND jel.party_id = p_party_id
        AND a.deleted_at IS NULL
        AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
        AND (a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%' OR a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%')
        AND (p_from_date IS NULL OR je.entry_date >= p_from_date)
        AND (p_to_date IS NULL OR je.entry_date <= p_to_date)
        AND (v_filter_currency IS NULL OR UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) = v_filter_currency)
        AND public.fn_is_branch_scoped_row_allowed(je.company_id, COALESCE(jel.branch_id, je.branch_id))
    ) sub
  ) t;

  RETURN v_movements;
END;
$function$;

-- 3. Anchor report_debt_aging to fn_canonical_party_balances (0.00 variance with canonical receivables)
CREATE OR REPLACE FUNCTION public.report_debt_aging(p_company_id uuid)
RETURNS TABLE(
  customer_name text,
  total numeric,
  days_0_30 numeric,
  days_31_60 numeric,
  days_61_90 numeric,
  days_90_plus numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_branch_id uuid;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, NULL);

  RETURN QUERY
  WITH debtors AS (
    SELECT
      b.party_id,
      COALESCE(p.name, 'عميل نقدي')::text AS c_name,
      ROUND(b.net_base_balance, 2) AS net_balance
    FROM public.fn_canonical_party_balances(p_company_id, v_branch_id) b
    JOIN public.parties p ON p.id = b.party_id AND p.deleted_at IS NULL
    WHERE b.party_type IN ('customer', 'both')
      AND b.net_base_balance > 0
  ),
  inv_ranked AS (
    SELECT
      i.party_id,
      COALESCE(i.due_date, i.issue_date) AS eff_date,
      i.total_amount AS amt,
      d.net_balance,
      SUM(i.total_amount) OVER (
        PARTITION BY i.party_id
        ORDER BY i.issue_date DESC, i.created_at DESC, i.id DESC
      ) AS cum_amt
    FROM public.invoices i
    JOIN debtors d ON d.party_id = i.party_id
    WHERE i.company_id = p_company_id
      AND i.type = 'sale'
      AND COALESCE(LOWER(TRIM(i.payment_method)), 'credit') <> 'cash'
      AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
      AND i.status IN ('posted', 'confirmed', 'partially_paid', 'paid')
      AND i.deleted_at IS NULL
      AND i.total_amount > 0
      AND (v_branch_id IS NULL OR i.branch_id = v_branch_id OR i.branch_id IS NULL)
  ),
  fifo_slices AS (
    SELECT
      r.party_id,
      r.eff_date,
      GREATEST(0::numeric, LEAST(r.amt, r.net_balance - (r.cum_amt - r.amt))) AS slice_amt
    FROM inv_ranked r
    WHERE (r.cum_amt - r.amt) < r.net_balance
  ),
  bucketed AS (
    SELECT
      fs.party_id,
      COALESCE(SUM(fs.slice_amt) FILTER (WHERE fs.eff_date >= CURRENT_DATE - INTERVAL '30 days'), 0) AS raw_0_30,
      COALESCE(SUM(fs.slice_amt) FILTER (WHERE fs.eff_date BETWEEN CURRENT_DATE - INTERVAL '60 days' AND CURRENT_DATE - INTERVAL '31 days'), 0) AS raw_31_60,
      COALESCE(SUM(fs.slice_amt) FILTER (WHERE fs.eff_date BETWEEN CURRENT_DATE - INTERVAL '90 days' AND CURRENT_DATE - INTERVAL '61 days'), 0) AS raw_61_90
    FROM fifo_slices fs
    GROUP BY fs.party_id
  ),
  reconciled AS (
    SELECT
      d.c_name,
      d.net_balance,
      LEAST(d.net_balance, ROUND(COALESCE(bk.raw_0_30, 0), 2)) AS d0_30,
      bk.raw_31_60,
      bk.raw_61_90
    FROM debtors d
    LEFT JOIN bucketed bk ON bk.party_id = d.party_id
  ),
  step2 AS (
    SELECT
      r.c_name,
      r.net_balance,
      r.d0_30,
      LEAST(r.net_balance - r.d0_30, ROUND(COALESCE(r.raw_31_60, 0), 2)) AS d31_60,
      r.raw_61_90
    FROM reconciled r
  ),
  step3 AS (
    SELECT
      s.c_name,
      s.net_balance,
      s.d0_30,
      s.d31_60,
      LEAST(s.net_balance - s.d0_30 - s.d31_60, ROUND(COALESCE(s.raw_61_90, 0), 2)) AS d61_90
    FROM step2 s
  )
  SELECT
    s3.c_name AS customer_name,
    ROUND(s3.net_balance, 2) AS total,
    ROUND(s3.d0_30, 2) AS days_0_30,
    ROUND(s3.d31_60, 2) AS days_31_60,
    ROUND(s3.d61_90, 2) AS days_61_90,
    ROUND(s3.net_balance - s3.d0_30 - s3.d31_60 - s3.d61_90, 2) AS days_90_plus
  FROM step3 s3
  ORDER BY 2 DESC, 1 ASC;
END;
$function$;

-- 4. Filter get_debt_task_queue to active collectible canonical debtors only
CREATE OR REPLACE FUNCTION public.get_debt_task_queue(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_collector_id uuid DEFAULT NULL::uuid,
  p_window_days integer DEFAULT 7,
  p_limit integer DEFAULT 200
)
RETURNS TABLE(
  task_id text,
  task_type character varying,
  party_id uuid,
  party_name text,
  party_phone text,
  currency_code text,
  amount numeric,
  reference_info text,
  urgency character varying,
  priority character varying,
  due_at timestamp with time zone,
  is_overdue boolean,
  assigned_to uuid,
  assigned_name text,
  escalation_stage character varying
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_today DATE := CURRENT_DATE;
    v_window DATE := CURRENT_DATE + GREATEST(COALESCE(p_window_days, 7), 0);
    v_critical integer := 30;
    v_stage_call integer := 30;
    v_stage_visit integer := 60;
    v_stage_legal integer := 90;
    v_allowed_branches uuid[];
    v_target_branches uuid[];
    v_is_super boolean;
    v_has_all_branches boolean := false;
    v_query_limit integer := GREATEST(COALESCE(p_limit, 200), 1);
BEGIN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    PERFORM public.fn_assert_company_access(p_company_id);
    v_is_super := public.is_super_admin();

    SELECT COALESCE(c.critical_days, 30),
           COALESCE(c.stage_call_days, 30),
           COALESCE(c.stage_visit_days, 60),
           COALESCE(c.stage_legal_days, 90)
      INTO v_critical, v_stage_call, v_stage_visit, v_stage_legal
      FROM public.debt_followup_config c
     WHERE c.company_id = p_company_id
     LIMIT 1;

    SELECT ARRAY_AGG(b) INTO v_allowed_branches
    FROM public.get_auth_branches(p_company_id) AS b;

    IF v_allowed_branches IS NULL OR ARRAY_LENGTH(v_allowed_branches, 1) = 0 THEN
        IF v_is_super OR current_user IN ('postgres', 'supabase_admin') THEN
            SELECT ARRAY_AGG(id) INTO v_allowed_branches
            FROM public.branches WHERE company_id = p_company_id;
        ELSE
            RETURN;
        END IF;
    END IF;

    IF p_branch_id IS NOT NULL THEN
        IF NOT (p_branch_id = ANY(v_allowed_branches)) AND NOT v_is_super THEN
            RETURN;
        END IF;
        v_target_branches := ARRAY[p_branch_id];
    ELSE
        v_target_branches := v_allowed_branches;
        SELECT (COUNT(*) = (SELECT COUNT(*) FROM public.branches WHERE company_id = p_company_id))
          INTO v_has_all_branches
        FROM unnest(v_allowed_branches);
    END IF;

    RETURN QUERY
    WITH canonical_debtors AS (
        SELECT b.party_id, b.net_base_balance
          FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b
         WHERE b.party_type IN ('customer', 'both')
           AND b.is_collectible = true
           AND b.net_base_balance > 0.01
    ),
    overdue_raw AS (
        SELECT i.party_id,
               i.currency_code,
               SUM(i.total_amount - COALESCE(i.paid_amount, 0)) AS overdue_amount,
               MAX(v_today - i.due_date) AS max_days_overdue,
               MIN(i.due_date)           AS oldest_due
        FROM public.invoices i
        JOIN canonical_debtors cd ON cd.party_id = i.party_id
        WHERE i.company_id = p_company_id
          AND i.type = 'sale'
          AND i.status IN ('posted', 'confirmed', 'partially_paid')
          AND COALESCE(LOWER(TRIM(i.payment_method)), 'credit') <> 'cash'
          AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
          AND i.deleted_at IS NULL
          AND i.due_date < v_today
          AND (i.total_amount - COALESCE(i.paid_amount, 0)) > 0
          AND (v_is_super OR v_has_all_branches OR i.branch_id = ANY(v_target_branches))
        GROUP BY i.party_id, i.currency_code
    ),
    overdue_party AS (
        SELECT DISTINCT ON (o.party_id)
               o.party_id, o.currency_code, o.overdue_amount,
               o.max_days_overdue, o.oldest_due
        FROM overdue_raw o
        ORDER BY o.party_id, o.overdue_amount DESC
    ),
    inv_candidates AS (
        SELECT i.id,
               i.party_id,
               i.currency_code,
               (i.total_amount - COALESCE(i.paid_amount, 0)) AS open_amount,
               i.invoice_number,
               i.due_date,
               ROW_NUMBER() OVER (
                   PARTITION BY i.party_id
                   ORDER BY i.due_date ASC, (i.total_amount - COALESCE(i.paid_amount, 0)) DESC
               ) AS rn
        FROM public.invoices i
        JOIN canonical_debtors cd ON cd.party_id = i.party_id
        WHERE i.company_id = p_company_id
          AND i.type = 'sale'
          AND i.status IN ('posted', 'confirmed', 'partially_paid')
          AND COALESCE(LOWER(TRIM(i.payment_method)), 'credit') <> 'cash'
          AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
          AND i.deleted_at IS NULL
          AND i.due_date <= v_window
          AND (i.total_amount - COALESCE(i.paid_amount, 0)) > 0
          AND (v_is_super OR v_has_all_branches OR i.branch_id = ANY(v_target_branches))
    ),
    tasks AS (
        SELECT 'inv:' || c.id::text AS task_key,
               'due_today'::VARCHAR AS task_type,
               c.party_id AS party_id,
               c.currency_code::TEXT AS currency_code,
               c.open_amount::NUMERIC AS amount,
               COALESCE(c.invoice_number, c.id::TEXT)::TEXT AS reference_info,
               'high'::VARCHAR AS urgency,
               'high'::VARCHAR AS priority,
               (c.due_date)::timestamptz AS due_at,
               (c.due_date < v_today) AS is_overdue
        FROM inv_candidates c
        WHERE c.rn <= 2

        UNION ALL

        SELECT 'prom:' || pp.id::text,
               (CASE WHEN pp.promise_date < v_today THEN 'broken_promise' ELSE 'promise_due' END)::VARCHAR,
               pp.party_id, pp.currency_code::TEXT, pp.amount,
               ('promise ' || to_char(pp.promise_date, 'YYYY-MM-DD'))::TEXT,
               (CASE WHEN pp.promise_date < v_today THEN 'critical' ELSE 'high' END)::VARCHAR,
               (CASE WHEN pp.promise_date < v_today THEN 'urgent' ELSE 'high' END)::VARCHAR,
               pp.promise_date::timestamptz,
               (pp.promise_date < v_today)
        FROM public.debt_payment_promises pp
        JOIN canonical_debtors cd ON cd.party_id = pp.party_id
        WHERE pp.company_id = p_company_id
          AND pp.status = 'pending'
          AND pp.promise_date <= v_window

        UNION ALL

        SELECT 'act:' || ca.id::text,
               'follow_up'::VARCHAR,
               ca.customer_id, NULL::TEXT, NULL::NUMERIC,
               ca.subject::TEXT,
               (CASE WHEN ca.scheduled_at::DATE < v_today THEN 'critical' ELSE 'high' END)::VARCHAR,
               ca.priority::VARCHAR,
               ca.scheduled_at,
               (ca.scheduled_at::DATE < v_today)
        FROM public.customer_activities ca
        JOIN canonical_debtors cd ON cd.party_id = ca.customer_id
        JOIN public.parties cp ON cp.id = ca.customer_id AND cp.deleted_at IS NULL
        WHERE ca.company_id = p_company_id
          AND ca.status = 'pending'
          AND ca.scheduled_at IS NOT NULL
          AND ca.scheduled_at::DATE <= v_window
          AND (v_is_super OR v_has_all_branches OR cp.branch_id = ANY(v_target_branches))

        UNION ALL

        SELECT 'party:' || o.party_id::text,
               'critical_debt'::VARCHAR,
               o.party_id, o.currency_code::TEXT, o.overdue_amount,
               ('overdue ' || o.max_days_overdue::TEXT || ' days')::TEXT,
               'critical'::VARCHAR, 'urgent'::VARCHAR,
               o.oldest_due::timestamptz, true
        FROM overdue_party o
        WHERE o.max_days_overdue >= v_critical

        UNION ALL

        SELECT 'msg:' || dm.id::text,
               'failed_message'::VARCHAR,
               dm.party_id, NULL::TEXT, NULL::NUMERIC,
               COALESCE(dm.error_info, 'failed message')::TEXT,
               'medium'::VARCHAR, 'medium'::VARCHAR,
               dm.created_at, false
        FROM public.debt_message_log dm
        JOIN canonical_debtors cd ON cd.party_id = dm.party_id
        WHERE dm.company_id = p_company_id
          AND dm.status = 'failed'
          AND dm.created_at::DATE = v_today
    ),
    enriched AS (
        SELECT t.task_key,
               t.task_type,
               p.id              AS party_id,
               p.name::TEXT      AS party_name,
               p.phone::TEXT     AS party_phone,
               t.currency_code,
               CASE
                 WHEN t.task_type IN ('due_today', 'critical_debt') AND t.amount IS NOT NULL
                   THEN LEAST(t.amount, cd.net_base_balance)
                 ELSE t.amount
               END AS amount,
               t.reference_info,
               t.urgency,
               t.priority,
               t.due_at,
               t.is_overdue,
               a.collector_id,
               pr.full_name::TEXT AS assigned_name,
               (CASE
                    WHEN COALESCE(o.max_days_overdue, 0) >= v_stage_legal THEN 'legal'
                    WHEN COALESCE(o.max_days_overdue, 0) >= v_stage_visit THEN 'visit'
                    WHEN COALESCE(o.max_days_overdue, 0) >= v_stage_call  THEN 'call'
                    WHEN COALESCE(o.max_days_overdue, 0) >= v_critical   THEN 'reminder'
                    ELSE 'monitor'
                END)::VARCHAR AS escalation_stage,
               ROW_NUMBER() OVER (
                   PARTITION BY t.task_type
                   ORDER BY CASE t.urgency WHEN 'critical' THEN 0 WHEN 'high' THEN 1 ELSE 2 END,
                            t.due_at ASC NULLS LAST
               ) AS type_rank
        FROM tasks t
        JOIN canonical_debtors cd ON cd.party_id = t.party_id
        JOIN public.parties p ON p.id = t.party_id AND p.deleted_at IS NULL
        LEFT JOIN public.debt_collector_assignments a
               ON a.company_id = p_company_id AND a.party_id = t.party_id AND a.is_active
        LEFT JOIN public.profiles pr ON pr.id = a.collector_id
        LEFT JOIN overdue_party o ON o.party_id = t.party_id
        WHERE (p_collector_id IS NULL OR a.collector_id = p_collector_id)
          AND (v_is_super OR v_has_all_branches OR p.branch_id = ANY(v_target_branches))
    )
    SELECT e.task_key,
           e.task_type,
           e.party_id,
           e.party_name,
           e.party_phone,
           e.currency_code,
           e.amount,
           e.reference_info,
           e.urgency,
           e.priority,
           e.due_at,
           e.is_overdue,
           e.collector_id,
           e.assigned_name,
           e.escalation_stage
    FROM enriched e
    ORDER BY e.type_rank ASC,
             CASE e.urgency WHEN 'critical' THEN 0 WHEN 'high' THEN 1 ELSE 2 END,
             e.due_at ASC NULLS LAST
    LIMIT v_query_limit;
END;
$function$;

-- 5. Fix get_debt_analytics_summary (exclude deleted/non-customer opening balances + accurate b0_30 count)
CREATE OR REPLACE FUNCTION public.get_debt_analytics_summary(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_result JSON;
    v_allowed_branches uuid[];
    v_due_soon integer;
    v_critical integer;
    v_rem_window integer;
    v_base_currency text;
    v_is_super boolean;
    v_gross_receivables numeric := 0;
    v_collectible_receivables numeric := 0;
    v_non_collectible_receivables numeric := 0;
    v_non_collectible_count bigint := 0;
    v_total_debtors bigint := 0;
    v_collectible_debtors bigint := 0;
    v_opening_balances_total numeric := 0;
    v_pending_promises bigint := 0;
    v_pending_promises_amount numeric := 0;
    v_broken_promises bigint := 0;
    v_broken_promises_amount numeric := 0;
    v_sent_messages bigint := 0;
    v_failed_messages bigint := 0;
    v_failed_messages_24h bigint := 0;
BEGIN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    v_is_super := public.is_super_admin() OR current_user IN ('postgres', 'supabase_admin');

    IF auth.uid() IS NOT NULL THEN
        PERFORM public.fn_assert_company_access(p_company_id);
    END IF;

    SELECT c.due_soon_days, c.critical_days, c.reminder_window_days
      INTO v_due_soon, v_critical, v_rem_window
      FROM public.debt_followup_config c
     WHERE c.company_id = p_company_id
     LIMIT 1;

    v_due_soon   := COALESCE(v_due_soon, 7);
    v_critical   := COALESCE(v_critical, 30);
    v_rem_window := COALESCE(v_rem_window, 3);

    SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency::TEXT), ''), 'SAR')) INTO v_base_currency
      FROM public.companies c
     WHERE c.id = p_company_id;
    v_base_currency := COALESCE(v_base_currency, 'SAR');

    SELECT ARRAY_AGG(b) INTO v_allowed_branches
    FROM public.get_auth_branches(p_company_id) AS b;

    IF v_allowed_branches IS NULL OR ARRAY_LENGTH(v_allowed_branches, 1) = 0 THEN
        IF v_is_super THEN
            SELECT ARRAY_AGG(id) INTO v_allowed_branches FROM public.branches WHERE company_id = p_company_id;
        ELSE
            RETURN '{}'::JSON;
        END IF;
    END IF;

    IF p_branch_id IS NOT NULL THEN
        IF NOT (p_branch_id = ANY(v_allowed_branches)) AND NOT v_is_super THEN
            RETURN '{}'::JSON;
        END IF;
    END IF;

    SELECT
      COALESCE(ROUND(SUM(b.net_base_balance) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.net_base_balance > 0), 2), 0),
      COALESCE(ROUND(SUM(b.net_base_balance) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.is_collectible AND b.net_base_balance > 0), 2), 0),
      COALESCE(ROUND(SUM(b.net_base_balance) FILTER (WHERE b.party_type IN ('customer', 'both') AND NOT b.is_collectible AND b.net_base_balance > 0), 2), 0),
      COALESCE(COUNT(*) FILTER (WHERE b.party_type IN ('customer', 'both') AND NOT b.is_collectible AND b.net_base_balance > 0), 0),
      COALESCE(COUNT(*) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.net_base_balance > 0), 0),
      COALESCE(COUNT(*) FILTER (WHERE b.party_type IN ('customer', 'both') AND b.is_collectible AND b.net_base_balance > 0), 0)
    INTO
      v_gross_receivables,
      v_collectible_receivables,
      v_non_collectible_receivables,
      v_non_collectible_count,
      v_total_debtors,
      v_collectible_debtors
    FROM public.fn_canonical_party_balances(p_company_id, p_branch_id) b;

    SELECT
      COALESCE(COUNT(*) FILTER (WHERE pp.status = 'pending'), 0),
      COALESCE(ROUND(SUM(pp.amount) FILTER (WHERE pp.status = 'pending'), 2), 0),
      COALESCE(COUNT(*) FILTER (WHERE pp.status = 'broken'), 0),
      COALESCE(ROUND(SUM(pp.amount) FILTER (WHERE pp.status = 'broken'), 2), 0)
    INTO v_pending_promises, v_pending_promises_amount, v_broken_promises, v_broken_promises_amount
    FROM public.debt_payment_promises pp
    JOIN public.parties pt ON pt.id = pp.party_id AND pt.deleted_at IS NULL
    WHERE pp.company_id = p_company_id
      AND (p_branch_id IS NULL OR pt.branch_id = p_branch_id OR pt.branch_id IS NULL);

    SELECT
      COALESCE(COUNT(*) FILTER (WHERE ml.status = 'sent'), 0),
      COALESCE(COUNT(*) FILTER (WHERE ml.status = 'failed'), 0),
      COALESCE(COUNT(*) FILTER (WHERE ml.status = 'failed' AND ml.created_at >= NOW() - INTERVAL '24 hours'), 0)
    INTO v_sent_messages, v_failed_messages, v_failed_messages_24h
    FROM public.debt_message_log ml
    WHERE ml.company_id = p_company_id;

    WITH latest_rates AS (
        SELECT DISTINCT ON (UPPER(TRIM(er.currency_code)))
            UPPER(TRIM(er.currency_code)) AS cur,
            er.rate_to_base
        FROM public.exchange_rates er
        WHERE er.company_id = p_company_id
          AND er.effective_date <= CURRENT_DATE
        ORDER BY UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
    )
    SELECT COALESCE(ROUND(SUM(
      CASE
        WHEN UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_base_currency
          THEN CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END
        ELSE (CASE WHEN ob.direction = 'debit' THEN 1 ELSE -1 END)
             * public.fn_to_base_amount(ob.currency_code, ob.amount, lr.rate_to_base, v_base_currency)
      END
    ), 2), 0)
    INTO v_opening_balances_total
    FROM public.party_opening_balances ob
    JOIN public.parties pt
      ON pt.id = ob.party_id
     AND pt.deleted_at IS NULL
     AND pt.type IN ('customer', 'both')
    LEFT JOIN latest_rates lr ON lr.cur = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
    WHERE ob.company_id = p_company_id
      AND (p_branch_id IS NULL OR COALESCE(ob.branch_id, pt.branch_id) = p_branch_id OR COALESCE(ob.branch_id, pt.branch_id) IS NULL);

    WITH dashboard_data AS (
        SELECT * FROM public.get_debt_followup_dashboard(
            p_company_id, v_due_soon, v_critical, v_rem_window, p_branch_id, 100000)
    ),
    rates AS (
        SELECT DISTINCT ON (UPPER(TRIM(er.currency_code)))
            UPPER(TRIM(er.currency_code)) AS currency_code,
            er.rate_to_base
        FROM public.exchange_rates er
        WHERE er.company_id = p_company_id
          AND er.effective_date <= CURRENT_DATE
        ORDER BY UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
    ),
    converted_debtors AS (
        SELECT
            d.*,
            public.fn_to_base_amount(d.currency_code, d.outstanding_balance, r.rate_to_base, v_base_currency) AS converted_balance,
            public.fn_to_base_amount(d.currency_code, d.overdue_amount, r.rate_to_base, v_base_currency) AS converted_overdue
        FROM dashboard_data d
        LEFT JOIN rates r ON r.currency_code = UPPER(TRIM(d.currency_code))
    ),
    currency_agg AS (
        SELECT
            cb.currency_code,
            ROUND(SUM(cb.currency_balance), 2) AS balance,
            ROUND(SUM(cb.base_balance), 2) AS base_balance,
            COUNT(DISTINCT cb.party_id) AS cnt
        FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
        WHERE cb.party_type IN ('customer', 'both')
          AND cb.currency_balance > 0
        GROUP BY cb.currency_code
    )
    SELECT json_build_object(
        'total_receivables', v_gross_receivables,
        'gross_receivables', v_gross_receivables,
        'collectible_receivables', v_collectible_receivables,
        'non_collectible_receivables', v_non_collectible_receivables,
        'non_collectible_count', v_non_collectible_count,
        'overdue_receivables',
            COALESCE((SELECT ROUND(SUM(converted_overdue), 2) FROM converted_debtors WHERE overdue_amount > 0), 0)::NUMERIC,
        'due_today',
            COALESCE((SELECT ROUND(SUM(converted_balance), 2) FROM converted_debtors WHERE classification = 'due_today'), 0)::NUMERIC,
        'opening_balances_total', v_opening_balances_total,
        'pending_promises', v_pending_promises,
        'pending_promises_amount', v_pending_promises_amount,
        'broken_promises', v_broken_promises,
        'broken_promises_amount', v_broken_promises_amount,
        'broken_promises_count', v_broken_promises,
        'sent_messages', v_sent_messages,
        'failed_messages', v_failed_messages,
        'failed_messages_24h', v_failed_messages_24h,
        'total_debtors', v_total_debtors,
        'collectible_debtors', v_collectible_debtors,
        'critical_debtors',
            (SELECT COUNT(DISTINCT party_id) FROM dashboard_data WHERE classification = 'critical'),
        'needs_reminder',
            (SELECT COUNT(DISTINCT party_id) FROM dashboard_data WHERE reminder_status = 'needs_reminder'),
        'aging',
            (SELECT json_build_array(
                json_build_object(
                    'key', 'b0_30',
                    'value', ROUND((COALESCE(SUM(GREATEST(converted_balance - converted_overdue, 0)), 0) + COALESCE(SUM(converted_overdue) FILTER (WHERE COALESCE(days_overdue, 0) <= 30), 0))::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE (converted_balance - converted_overdue) > 0.01 OR COALESCE(days_overdue, 0) <= 30)),
                json_build_object(
                    'key', 'b31_60',
                    'value', ROUND(COALESCE(SUM(converted_overdue) FILTER (WHERE days_overdue > 30 AND days_overdue <= 60), 0)::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE days_overdue > 30 AND days_overdue <= 60)),
                json_build_object(
                    'key', 'b61_90',
                    'value', ROUND(COALESCE(SUM(converted_overdue) FILTER (WHERE days_overdue > 60 AND days_overdue <= 90), 0)::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE days_overdue > 60 AND days_overdue <= 90)),
                json_build_object(
                    'key', 'b90_plus',
                    'value', ROUND(COALESCE(SUM(converted_overdue) FILTER (WHERE days_overdue > 90), 0)::NUMERIC, 2),
                    'count', COUNT(DISTINCT party_id) FILTER (WHERE days_overdue > 90))
            ) FROM converted_debtors WHERE outstanding_balance > 0),
        'by_currency',
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'currency', currency_code,
                        'currency_code', currency_code,
                        'balance', balance,
                        'base_balance', base_balance,
                        'count', cnt
                    )
                    ORDER BY CASE currency_code WHEN 'SAR' THEN 1 WHEN 'YER' THEN 2 WHEN 'USD' THEN 3 WHEN 'OMR' THEN 4 ELSE 5 END, currency_code
                )
                FROM currency_agg
            ), '[]'::JSON)
    ) INTO v_result;

    RETURN COALESCE(v_result, '{}'::JSON);
END;
$function$;

-- 6. Harden Enforcement Triggers with Soft-Delete / No-Op Guards
CREATE OR REPLACE FUNCTION public.fn_enforce_cash_invoice_settlement()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF TG_OP = 'UPDATE'
     AND OLD.status = 'paid'
     AND NEW.status = 'paid'
     AND NEW.paid_amount = NEW.total_amount THEN
    RETURN NEW;
  END IF;

  IF NEW.deleted_at IS NULL
     AND NEW.type IN ('sale', 'purchase')
     AND LOWER(TRIM(COALESCE(NEW.payment_method, ''))) = 'cash'
     AND NEW.status IN ('posted', 'confirmed', 'partially_paid', 'paid')
     AND COALESCE(NEW.total_amount, 0) > 0 THEN
    NEW.paid_amount := NEW.total_amount;
    NEW.status := 'paid';
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_enforce_journal_line_accounting_policy()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_base_currency text := 'SAR';
  v_net_base numeric;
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

-- 7. Upgrade audit_accounting_consistency (8 receivables sources + branch-aware + task queue + anon check)
CREATE OR REPLACE FUNCTION public.audit_accounting_consistency(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_branch uuid;
  v_dash jsonb;
  v_totals json;
  v_cust json;
  v_rep json;
  v_sales jsonb;
  v_debt_analytics json;
  v_dash_rec numeric := 0;
  v_totals_rec numeric := 0;
  v_cust_rec numeric := 0;
  v_rep_rec numeric := 0;
  v_sales_rec numeric := 0;
  v_debt_rec numeric := 0;
  v_view_rec numeric := NULL;
  v_aging_rec numeric := NULL;
  v_dash_pay numeric := 0;
  v_totals_pay numeric := 0;
  v_rep_pay numeric := 0;
  v_view_pay numeric := NULL;
  v_max_rec_var numeric := 0;
  v_max_pay_var numeric := 0;
  v_suppliers_in_followup integer := 0;
  v_zero_bal_tasks integer := 0;
  v_anon_exec_cnt integer := 0;
  v_legacy_cash_posted integer := 0;
  v_report_debts_overloads integer := 0;
  v_unbalanced_journals integer := 0;
  v_collectible_rec numeric := 0;
  v_non_collectible_rec numeric := 0;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  v_dash := public.get_dashboard_summary(p_company_id, v_branch, CURRENT_DATE, CURRENT_DATE);
  v_totals := public.get_dashboard_totals(p_company_id, v_branch);
  v_cust := public.get_customer_stats(p_company_id);
  v_rep := public.report_debts(p_company_id, v_branch);
  v_sales := public.get_sales_stats_summary(p_company_id, v_branch, NULL, NULL);
  v_debt_analytics := public.get_debt_analytics_summary(p_company_id, v_branch);

  v_dash_rec := COALESCE((v_dash ->> 'total_debts')::numeric, 0);
  v_totals_rec := COALESCE((v_totals ->> 'total_debts')::numeric, 0);
  v_cust_rec := COALESCE((v_cust ->> 'totalOutstanding')::numeric, 0);
  v_rep_rec := COALESCE((v_rep -> 'summary' ->> 'receivables')::numeric, 0);
  v_sales_rec := COALESCE((v_sales ->> 'total_remaining_credit')::numeric, 0);
  v_debt_rec := COALESCE((v_debt_analytics ->> 'total_receivables')::numeric, 0);
  v_collectible_rec := COALESCE((v_debt_analytics ->> 'collectible_receivables')::numeric, 0);
  v_non_collectible_rec := COALESCE((v_debt_analytics ->> 'non_collectible_receivables')::numeric, 0);

  v_dash_pay := COALESCE((v_dash ->> 'total_supplier_debts')::numeric, 0);
  v_totals_pay := COALESCE((v_totals ->> 'total_supplier_debts')::numeric, 0);
  v_rep_pay := COALESCE((v_rep -> 'summary' ->> 'payables')::numeric, 0);

  IF v_branch IS NULL THEN
    SELECT
      COALESCE(ROUND(SUM(pb.balance) FILTER (WHERE pb.type IN ('customer', 'both') AND pb.balance > 0), 2), 0),
      COALESCE(ROUND(SUM(ABS(pb.balance)) FILTER (WHERE pb.type IN ('supplier', 'both') AND pb.balance < 0), 2), 0)
    INTO v_view_rec, v_view_pay
    FROM public.party_balances pb
    JOIN public.parties p ON p.id = pb.party_id
    WHERE pb.company_id = p_company_id
      AND p.deleted_at IS NULL;

    SELECT COALESCE(ROUND(SUM(a.total), 2), 0)
      INTO v_aging_rec
      FROM public.report_debt_aging(p_company_id) a;

    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec, v_aging_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec, v_aging_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  ELSE
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay);
  END IF;

  SELECT COUNT(*)::integer
    INTO v_suppliers_in_followup
    FROM public.get_debt_followup_dashboard(p_company_id, 7, 30, 3, v_branch, 100000) d
    JOIN public.parties p ON p.id = d.party_id
   WHERE p.type = 'supplier';

  SELECT COUNT(*)::integer
    INTO v_zero_bal_tasks
    FROM public.get_debt_task_queue(p_company_id, v_branch, NULL, 7, 200) q
    LEFT JOIN public.fn_canonical_party_balances(p_company_id, v_branch) b ON b.party_id = q.party_id
   WHERE COALESCE(b.net_base_balance, 0) <= 0.01
      OR b.party_type = 'supplier'
      OR NOT COALESCE(b.is_collectible, true);

  SELECT COUNT(*)::integer
    INTO v_anon_exec_cnt
    FROM pg_proc pr
    JOIN pg_namespace ns ON ns.oid = pr.pronamespace
   WHERE ns.nspname = 'public'
     AND pr.proname IN (
       'fn_canonical_party_currency_balances',
       'fn_canonical_party_balances',
       'get_dashboard_summary',
       'get_dashboard_totals',
       'get_customer_stats',
       'report_debts',
       'get_sales_stats_summary',
       'get_debt_analytics_summary',
       'get_debt_followup_dashboard',
       'get_debt_task_queue',
       'get_debt_party_overview',
       'get_party_statement',
       'report_debt_aging',
       'get_customer_credit_analytics_v1',
       'audit_accounting_consistency'
     )
     AND has_function_privilege('anon', pr.oid, 'EXECUTE');

  SELECT COUNT(*)::integer
    INTO v_legacy_cash_posted
    FROM public.invoices i
   WHERE i.company_id = p_company_id
     AND i.deleted_at IS NULL
     AND i.type = 'sale'
     AND LOWER(TRIM(COALESCE(i.payment_method, ''))) = 'cash'
     AND i.status = 'posted';

  SELECT COUNT(*)::integer
    INTO v_report_debts_overloads
    FROM pg_proc pr
    JOIN pg_namespace ns ON ns.oid = pr.pronamespace
   WHERE ns.nspname = 'public' AND pr.proname = 'report_debts';

  SELECT COUNT(*)::integer
    INTO v_unbalanced_journals
    FROM (
      SELECT je.id
      FROM public.journal_entries je
      JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id AND jel.deleted_at IS NULL
      WHERE je.company_id = p_company_id
        AND je.deleted_at IS NULL
        AND je.status = 'posted'
      GROUP BY je.id
      HAVING ABS(SUM(jel.debit_amount - jel.credit_amount)) > 0.05
    ) ub;

  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'branch_id', v_branch,
    'receivables', jsonb_build_object(
      'dashboard_summary', v_dash_rec,
      'dashboard_totals', v_totals_rec,
      'customer_stats', CASE WHEN v_branch IS NULL THEN v_cust_rec ELSE NULL END,
      'report_debts', v_rep_rec,
      'sales_stats_summary', v_sales_rec,
      'debt_analytics_summary', v_debt_rec,
      'party_balances_view', v_view_rec,
      'report_debt_aging', v_aging_rec,
      'collectible_receivables', v_collectible_rec,
      'non_collectible_receivables', v_non_collectible_rec,
      'collectible_split_matches', (ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)),
      'max_variance', v_max_rec_var
    ),
    'payables', jsonb_build_object(
      'dashboard_summary', v_dash_pay,
      'dashboard_totals', v_totals_pay,
      'report_debts', v_rep_pay,
      'party_balances_view', v_view_pay,
      'max_variance', v_max_pay_var
    ),
    'checks', jsonb_build_object(
      'suppliers_in_debt_followup_count', v_suppliers_in_followup,
      'zero_balance_tasks_in_debt_queue_count', v_zero_bal_tasks,
      'anon_executable_audited_rpcs_count', v_anon_exec_cnt,
      'report_debts_overload_count', v_report_debts_overloads,
      'unbalanced_posted_journals_count', v_unbalanced_journals,
      'legacy_unpaid_cash_invoices_count', v_legacy_cash_posted
    ),
    'is_consistent', (
      v_max_rec_var = 0
      AND v_max_pay_var = 0
      AND v_suppliers_in_followup = 0
      AND v_zero_bal_tasks = 0
      AND v_anon_exec_cnt = 0
      AND ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)
    )
  );
END;
$function$;

-- 8. Strict Permissions Across All Hardened RPCs
REVOKE ALL ON FUNCTION public.get_customer_credit_analytics_v1(uuid, uuid, text, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_credit_analytics_v1(uuid, uuid, text, integer) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_party_statement(uuid, uuid, date, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_party_statement(uuid, uuid, date, date, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.report_debt_aging(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_debt_aging(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_debt_task_queue(uuid, uuid, uuid, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_task_queue(uuid, uuid, uuid, integer, integer) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_debt_analytics_summary(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_analytics_summary(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.audit_accounting_consistency(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.audit_accounting_consistency(uuid, uuid) TO authenticated, service_role;
