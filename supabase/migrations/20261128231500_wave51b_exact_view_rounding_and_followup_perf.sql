-- =============================================================================
-- Wave 51b: Exact View Rounding Parity & Set-Based Debt Followup Performance
-- =============================================================================

-- 1. Align fn_canonical_party_currency_balances to round currency_balance BEFORE
--    translating to base_balance (exact parity with party_balances view).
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
STABLE
SECURITY DEFINER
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
        a.code LIKE '1100%'
        OR a.code LIKE '1121%'
        OR a.code LIKE '121%'
        OR a.code LIKE 'MZ-121%'
        OR a.code LIKE '2100%'
        OR a.code LIKE '231%'
        OR a.code LIKE 'MZ-231%'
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
    JOIN ar_ap_accounts a ON a.id = jel.account_id
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND je.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (
        v_target_branch IS NULL
        OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch
        OR COALESCE(jel.branch_id, je.branch_id) IS NULL
      )
    GROUP BY
      jel.party_id,
      UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency))
  ),
  opening_by_cur AS (
    SELECT
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
      SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END) AS cur_bal
    FROM public.party_opening_balances ob
    WHERE ob.company_id = p_company_id
      AND (v_target_branch IS NULL OR ob.branch_id = v_target_branch OR ob.branch_id IS NULL)
    GROUP BY
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
  ),
  merged AS (
    SELECT
      COALESCE(j.party_id, o.party_id) AS pid,
      COALESCE(j.cur, o.cur) AS cur,
      ROUND(COALESCE(j.cur_bal, 0) + COALESCE(o.cur_bal, 0), 2)::numeric(14,2) AS raw_bal,
      COALESCE(j.tx_count, 0)::integer AS tx_count,
      j.last_date
    FROM journal_by_cur j
    FULL OUTER JOIN opening_by_cur o
      ON o.party_id = j.party_id AND o.cur = j.cur
  )
  SELECT
    p.id AS party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    m.cur::text AS currency_code,
    m.raw_bal AS currency_balance,
    ROUND(
      CASE
        WHEN m.cur = v_base_currency THEN m.raw_bal
        WHEN m.raw_bal >= 0 THEN public.fn_to_base_amount(m.cur, m.raw_bal, lr.rate_to_base, v_base_currency)
        ELSE -public.fn_to_base_amount(m.cur, ABS(m.raw_bal), lr.rate_to_base, v_base_currency)
      END,
      4
    )::numeric AS base_balance,
    m.tx_count AS transaction_count,
    m.last_date AS last_activity_date
  FROM public.parties p
  JOIN merged m ON m.pid = p.id
  LEFT JOIN latest_rates lr ON lr.cur = m.cur
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (v_target_branch IS NULL OR p.branch_id = v_target_branch OR p.branch_id IS NULL);
END;
$function$;

-- 2. Keep full precision inside combined CTE of party_balances_by_currency, round only at outer SELECT
CREATE OR REPLACE VIEW public.party_balances_by_currency
WITH (security_invoker = true)
AS
WITH party_accts AS (
  SELECT a.id, a.company_id
  FROM public.accounts a
  WHERE a.deleted_at IS NULL
    AND (
      a.code LIKE '1100%'
      OR a.code LIKE '1121%'
      OR a.code LIKE '121%'
      OR a.code LIKE 'MZ-121%'
      OR a.code LIKE '2100%'
      OR a.code LIKE '231%'
      OR a.code LIKE 'MZ-231%'
    )
),
company_base AS (
  SELECT c.id AS company_id,
         UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')) AS base_currency
  FROM public.companies c
),
combined AS (
  SELECT
    jel.party_id,
    jel.company_id,
    UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) AS currency_code,
    SUM(
      CASE
        WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) <> COALESCE(cb.base_currency, 'SAR')
             AND COALESCE(jel.foreign_amount, 0) <> 0 THEN
          CASE WHEN jel.debit_amount >= jel.credit_amount THEN ABS(jel.foreign_amount) ELSE -ABS(jel.foreign_amount) END
        WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) <> COALESCE(cb.base_currency, 'SAR')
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
    )::numeric AS balance,
    COUNT(*)::integer AS transaction_count,
    MAX(je.entry_date) AS last_activity_date
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN party_accts pa ON pa.id = jel.account_id AND pa.company_id = jel.company_id
  LEFT JOIN company_base cb ON cb.company_id = jel.company_id
  WHERE jel.deleted_at IS NULL
    AND jel.party_id IS NOT NULL
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
  GROUP BY
    jel.party_id,
    jel.company_id,
    UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
  UNION ALL
  SELECT
    ob.party_id,
    ob.company_id,
    UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) AS currency_code,
    SUM(CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END)::numeric AS balance,
    0 AS transaction_count,
    NULL::date AS last_activity_date
  FROM public.party_opening_balances ob
  LEFT JOIN company_base cb ON cb.company_id = ob.company_id
  GROUP BY
    ob.party_id,
    ob.company_id,
    UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
)
SELECT
  party_id,
  company_id,
  currency_code,
  ROUND(SUM(balance), 2)::numeric(14,2) AS balance,
  SUM(transaction_count)::integer AS transaction_count,
  MAX(last_activity_date) AS last_activity_date
FROM combined
GROUP BY party_id, company_id, currency_code;

GRANT SELECT ON public.party_balances_by_currency TO authenticated, service_role;

-- 3. Set-based CTEs in get_debt_followup_dashboard (replaces 3 per-row LATERAL scans)
CREATE OR REPLACE FUNCTION public.get_debt_followup_dashboard(
  p_company_id uuid,
  p_due_soon_days integer DEFAULT 7,
  p_critical_days integer DEFAULT 30,
  p_reminder_window_days integer DEFAULT 3,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_limit integer DEFAULT NULL::integer
)
RETURNS TABLE(
  party_id uuid,
  party_name text,
  party_phone text,
  category text,
  credit_limit numeric,
  currency_code text,
  outstanding_balance numeric,
  overdue_amount numeric,
  oldest_due_date date,
  next_due_date date,
  days_overdue integer,
  classification text,
  reminder_status text,
  last_reminded_at timestamp with time zone,
  last_contact_date timestamp with time zone,
  has_broken_promise boolean,
  pending_promise_count bigint,
  pending_promise_amount numeric,
  pending_promise_date date,
  invoice_count bigint,
  opening_balance numeric,
  escalation_stage text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_today DATE := CURRENT_DATE;
    v_allowed_branches uuid[];
    v_target_branches uuid[];
    v_claims text := current_setting('request.jwt.claims', true);
    v_is_super boolean;
    v_has_all_branches boolean := false;
    v_stage_call integer;
    v_stage_visit integer;
    v_stage_legal integer;
    v_effective_limit integer;
    v_base_currency text := 'SAR';
BEGIN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    PERFORM public.fn_assert_company_access(p_company_id);

    v_effective_limit := COALESCE(p_limit, 100);

    SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
      INTO v_base_currency
      FROM public.companies c
     WHERE c.id = p_company_id
     LIMIT 1;
    v_base_currency := COALESCE(v_base_currency, 'SAR');

    SELECT c.stage_call_days, c.stage_visit_days, c.stage_legal_days
      INTO v_stage_call, v_stage_visit, v_stage_legal
      FROM public.debt_followup_config c
     WHERE c.company_id = p_company_id
     LIMIT 1;

    v_stage_call  := COALESCE(v_stage_call, 30);
    v_stage_visit := COALESCE(v_stage_visit, 60);
    v_stage_legal := COALESCE(v_stage_legal, 90);

    v_is_super := public.is_super_admin()
      OR (v_claims IS NOT NULL AND btrim(v_claims) <> '' AND left(btrim(v_claims), 1) = '{' AND (v_claims::jsonb ->> 'role') = 'service_role')
      OR ((v_claims IS NULL OR btrim(v_claims) = '') AND session_user IN ('postgres', 'supabase_admin'));

    SELECT ARRAY_AGG(b) INTO v_allowed_branches FROM public.get_auth_branches(p_company_id) AS b;

    IF v_allowed_branches IS NULL OR ARRAY_LENGTH(v_allowed_branches, 1) = 0 THEN
        IF v_is_super THEN
            SELECT ARRAY_AGG(id) INTO v_allowed_branches FROM public.branches WHERE company_id = p_company_id;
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
    WITH latest_rates AS (
        SELECT DISTINCT ON (UPPER(TRIM(er.currency_code)))
               UPPER(TRIM(er.currency_code)) AS cur,
               er.rate_to_base
          FROM public.exchange_rates er
         WHERE er.company_id = p_company_id
           AND er.effective_date <= v_today
         ORDER BY UPPER(TRIM(er.currency_code)), er.effective_date DESC, er.created_at DESC
    ),
    canonical_cur AS (
        SELECT *
          FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
         WHERE cb.party_type IN ('customer', 'both')
           AND cb.is_collectible = true
           AND cb.currency_balance > 0
    ),
    invoice_aging AS (
        SELECT i.party_id,
               UPPER(COALESCE(NULLIF(TRIM(i.currency_code), ''), v_base_currency)) AS cur,
               SUM(CASE WHEN i.due_date < v_today
                        THEN GREATEST(0, i.total_amount - COALESCE(i.paid_amount, 0)) ELSE 0 END) AS overdue_base_amount,
               MIN(i.due_date) FILTER (WHERE i.due_date < v_today) AS oldest_due_date,
               MIN(i.due_date) FILTER (WHERE i.due_date >= v_today) AS next_due_date,
               COUNT(*) AS invoice_count
          FROM public.invoices i
         WHERE i.company_id = p_company_id
           AND i.type = 'sale'
           AND COALESCE(LOWER(TRIM(i.payment_method)), 'credit') <> 'cash'
           AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
           AND i.status IN ('posted', 'confirmed', 'partially_paid')
           AND (i.total_amount - COALESCE(i.paid_amount, 0)) > 0
           AND i.deleted_at IS NULL
           AND i.party_id IS NOT NULL
           AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
           AND (p_branch_id IS NOT NULL OR v_is_super OR v_has_all_branches OR i.branch_id = ANY(v_target_branches))
         GROUP BY i.party_id, UPPER(COALESCE(NULLIF(TRIM(i.currency_code), ''), v_base_currency))
    ),
    opening_balances AS (
        SELECT ob.party_id,
               UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
               SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END) AS opening_amount
          FROM public.party_opening_balances ob
         WHERE ob.company_id = p_company_id
           AND (p_branch_id IS NULL OR ob.branch_id = p_branch_id)
           AND (p_branch_id IS NOT NULL OR v_is_super OR v_has_all_branches OR ob.branch_id = ANY(v_target_branches))
         GROUP BY ob.party_id, UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
    ),
    ranked_candidates AS (
        SELECT cb.party_id,
               p.name::TEXT AS party_name,
               p.phone::TEXT AS party_phone,
               COALESCE(pc.name, '---')::TEXT AS category,
               p.credit_limit,
               cb.currency_code,
               cb.currency_balance AS outstanding_balance,
               cb.base_balance AS sort_base_balance,
               CASE
                 WHEN COALESCE(ag.overdue_base_amount, 0) <= 0 THEN 0::numeric
                 WHEN cb.currency_code = v_base_currency THEN ROUND(ag.overdue_base_amount, 2)
                 WHEN COALESCE(lr.rate_to_base, 0) > 0 THEN ROUND(public.fn_from_base_amount(cb.currency_code, ag.overdue_base_amount, lr.rate_to_base), 2)
                 ELSE ROUND(ag.overdue_base_amount, 2)
               END AS overdue_amount,
               ag.oldest_due_date,
               ag.next_due_date,
               CASE WHEN ag.oldest_due_date IS NOT NULL THEN (v_today - ag.oldest_due_date) ELSE 0 END AS days_overdue,
               CASE
                   WHEN ag.oldest_due_date IS NOT NULL AND (v_today - ag.oldest_due_date) >= p_critical_days THEN 'critical'
                   WHEN ag.oldest_due_date IS NOT NULL AND ag.oldest_due_date < v_today THEN 'overdue'
                   WHEN ag.next_due_date = v_today THEN 'due_today'
                   WHEN ag.next_due_date IS NOT NULL AND ag.next_due_date <= v_today + p_due_soon_days THEN 'due_soon'
                   ELSE 'current'
               END AS classification,
               COALESCE(ag.invoice_count, 0) AS invoice_count,
               COALESCE(ob.opening_amount, 0) AS opening_balance
          FROM canonical_cur cb
          JOIN public.parties p
            ON p.id = cb.party_id
           AND p.deleted_at IS NULL
          LEFT JOIN public.party_categories pc ON pc.id = p.category_id
          LEFT JOIN latest_rates lr ON lr.cur = cb.currency_code
          LEFT JOIN invoice_aging ag ON ag.party_id = cb.party_id AND ag.cur = cb.currency_code
          LEFT JOIN opening_balances ob ON ob.party_id = cb.party_id AND ob.cur = cb.currency_code
         ORDER BY cb.base_balance DESC NULLS LAST,
                  CASE WHEN ag.oldest_due_date IS NOT NULL THEN (v_today - ag.oldest_due_date) ELSE 0 END DESC NULLS LAST
         LIMIT v_effective_limit
    ),
    promises_agg AS (
        SELECT pp.party_id,
               BOOL_OR(pp.status = 'broken') AS has_broken_promise,
               COUNT(*) FILTER (WHERE pp.status = 'pending') AS pending_promise_count,
               SUM(pp.amount) FILTER (WHERE pp.status = 'pending') AS pending_promise_amount,
               MIN(pp.promise_date) FILTER (WHERE pp.status = 'pending') AS pending_promise_date
          FROM public.debt_payment_promises pp
         WHERE pp.company_id = p_company_id
         GROUP BY pp.party_id
    ),
    reminded_agg AS (
        SELECT ml.party_id,
               MAX(ml.created_at) AS last_reminded_at
          FROM public.debt_message_log ml
         WHERE ml.company_id = p_company_id AND ml.status = 'sent'
         GROUP BY ml.party_id
    ),
    contact_agg AS (
        SELECT ca.customer_id AS party_id,
               MAX(ca.created_at) AS last_contact_date
          FROM public.customer_activities ca
         WHERE ca.company_id = p_company_id
         GROUP BY ca.customer_id
    )
    SELECT rc.party_id,
           rc.party_name,
           rc.party_phone,
           rc.category,
           rc.credit_limit,
           rc.currency_code,
           rc.outstanding_balance,
           LEAST(rc.overdue_amount, rc.outstanding_balance) AS overdue_amount,
           rc.oldest_due_date,
           rc.next_due_date,
           rc.days_overdue,
           rc.classification,
           CASE
               WHEN ra.last_reminded_at IS NOT NULL
                    AND ra.last_reminded_at >= NOW() - make_interval(days => p_reminder_window_days)
                    THEN 'reminded'
               ELSE 'needs_reminder'
           END AS reminder_status,
           ra.last_reminded_at,
           ca.last_contact_date,
           COALESCE(ps.has_broken_promise, false) AS has_broken_promise,
           COALESCE(ps.pending_promise_count, 0) AS pending_promise_count,
           COALESCE(ps.pending_promise_amount, 0) AS pending_promise_amount,
           ps.pending_promise_date,
           rc.invoice_count,
           rc.opening_balance,
           CASE
               WHEN rc.days_overdue >= v_stage_legal THEN 'legal'
               WHEN rc.days_overdue >= v_stage_visit THEN 'visit'
               WHEN rc.days_overdue >= v_stage_call  THEN 'call'
               WHEN rc.days_overdue >  p_critical_days THEN 'reminder'
               ELSE 'monitor'
           END AS escalation_stage
      FROM ranked_candidates rc
      LEFT JOIN promises_agg ps ON ps.party_id = rc.party_id
      LEFT JOIN reminded_agg ra ON ra.party_id = rc.party_id
      LEFT JOIN contact_agg ca ON ca.party_id = rc.party_id
     ORDER BY rc.sort_base_balance DESC NULLS LAST, rc.days_overdue DESC NULLS LAST;
END;
$function$;

-- 4. Speed up audit_accounting_consistency by passing CURRENT_DATE to get_dashboard_summary
--    (AR/AP balances in get_dashboard_summary are always point-in-time regardless of date range)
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
  v_view_rec numeric := 0;
  v_dash_pay numeric := 0;
  v_totals_pay numeric := 0;
  v_rep_pay numeric := 0;
  v_view_pay numeric := 0;
  v_max_rec_var numeric := 0;
  v_max_pay_var numeric := 0;
  v_suppliers_in_followup integer := 0;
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

  SELECT
    COALESCE(ROUND(SUM(pb.balance) FILTER (WHERE pb.type IN ('customer', 'both') AND pb.balance > 0), 2), 0),
    COALESCE(ROUND(SUM(ABS(pb.balance)) FILTER (WHERE pb.type IN ('supplier', 'both') AND pb.balance < 0), 2), 0)
  INTO v_view_rec, v_view_pay
  FROM public.party_balances pb
  JOIN public.parties p ON p.id = pb.party_id
  WHERE pb.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (v_branch IS NULL OR p.branch_id = v_branch OR p.branch_id IS NULL);

  v_dash_pay := COALESCE((v_dash ->> 'total_supplier_debts')::numeric, 0);
  v_totals_pay := COALESCE((v_totals ->> 'total_supplier_debts')::numeric, 0);
  v_rep_pay := COALESCE((v_rep -> 'summary' ->> 'payables')::numeric, 0);

  IF v_branch IS NULL THEN
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  ELSE
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  END IF;

  SELECT COUNT(*)::integer
    INTO v_suppliers_in_followup
    FROM public.get_debt_followup_dashboard(p_company_id, 7, 30, 3, v_branch, 100000) d
    JOIN public.parties p ON p.id = d.party_id
   WHERE p.type = 'supplier';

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
      'customer_stats', v_cust_rec,
      'report_debts', v_rep_rec,
      'sales_stats_summary', v_sales_rec,
      'debt_analytics_summary', v_debt_rec,
      'party_balances_view', v_view_rec,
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
      'report_debts_overload_count', v_report_debts_overloads,
      'unbalanced_posted_journals_count', v_unbalanced_journals,
      'legacy_unpaid_cash_invoices_count', v_legacy_cash_posted
    ),
    'is_consistent', (
      v_max_rec_var = 0
      AND v_max_pay_var = 0
      AND v_suppliers_in_followup = 0
      AND ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_debt_followup_dashboard(uuid, integer, integer, integer, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_debt_followup_dashboard(uuid, integer, integer, integer, uuid, integer) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.audit_accounting_consistency(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.audit_accounting_consistency(uuid, uuid) TO authenticated, service_role;
