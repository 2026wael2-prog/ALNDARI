-- =============================================================================
-- Wave 83: Scientific Performance Hardening for Canonical Party Balances & Audit
-- =============================================================================
-- 1. fn_canonical_party_currency_balances:
--    - Adds function-local SET work_mem = '32MB' to eliminate 2-batch temp disk
--      spills on the 86k journal_entry_lines x 108k journal_entries hash join.
--    - Factors the rare 'opening / ترحيل إقفال' exclusion into a small
--      MATERIALIZED anti-join CTE so PostgreSQL uses Index Only Scan on
--      idx_je_comp_status_id instead of a full Seq Scan on journal_entries.
-- 2. audit_accounting_consistency:
--    - Adds function-local SET statement_timeout = '45s' and SET work_mem = '32MB'
--      so the full 11-source cross-verification never times out under PostgREST's
--      default 8s role statement_timeout while keeping every independent check
--      100% intact.
-- =============================================================================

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
SET work_mem TO '32MB'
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
  excluded_opening AS MATERIALIZED (
    SELECT je_ex.id
    FROM public.journal_entries je_ex
    WHERE je_ex.company_id = p_company_id
      AND je_ex.reference_type = 'opening'
      AND je_ex.deleted_at IS NULL
      AND COALESCE(je_ex.description, '') LIKE '%ترحيل إقفال%'
  ),
  ar_ap_accounts AS MATERIALIZED (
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
  scoped_jel AS (
    SELECT
      jel.party_id,
      jel.account_id,
      jel.journal_entry_id,
      jel.currency_code,
      jel.debit_amount,
      jel.credit_amount,
      jel.foreign_amount,
      jel.exchange_rate,
      je.entry_date
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND (v_target_branch IS NULL OR jel.branch_id = v_target_branch)
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM excluded_opening eo WHERE eo.id = je.id)

    UNION ALL

    SELECT
      jel.party_id,
      jel.account_id,
      jel.journal_entry_id,
      jel.currency_code,
      jel.debit_amount,
      jel.credit_amount,
      jel.foreign_amount,
      jel.exchange_rate,
      je.entry_date
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN public.parties pt ON pt.id = jel.party_id AND pt.company_id = p_company_id AND pt.deleted_at IS NULL
    WHERE v_target_branch IS NOT NULL
      AND jel.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND jel.branch_id IS NULL
      AND COALESCE(je.branch_id, pt.branch_id) = v_target_branch
      AND je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM excluded_opening eo WHERE eo.id = je.id)
  ),
  journal_by_cur AS (
    SELECT
      s.party_id,
      UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency)) AS cur,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(s.foreign_amount, 0) <> 0 THEN
            CASE WHEN s.debit_amount >= s.credit_amount THEN ABS(s.foreign_amount) ELSE -ABS(s.foreign_amount) END
          WHEN UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(s.exchange_rate, 0) > 0 THEN
            CASE
              WHEN s.debit_amount >= s.credit_amount THEN
                public.fn_from_base_amount(UPPER(TRIM(s.currency_code)), s.debit_amount - s.credit_amount, s.exchange_rate)
              ELSE
                -public.fn_from_base_amount(UPPER(TRIM(s.currency_code)), s.credit_amount - s.debit_amount, s.exchange_rate)
            END
          ELSE
            s.debit_amount - s.credit_amount
        END
      ) AS cur_bal,
      COUNT(*)::integer AS tx_count,
      MAX(s.entry_date) AS last_date
    FROM scoped_jel s
    JOIN ar_ap_accounts aa ON aa.id = s.account_id
    GROUP BY s.party_id, UPPER(COALESCE(NULLIF(TRIM(s.currency_code), ''), v_base_currency))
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

ALTER FUNCTION public.audit_accounting_consistency(uuid, uuid)
  SET statement_timeout = '45s';
ALTER FUNCTION public.audit_accounting_consistency(uuid, uuid)
  SET work_mem = '32MB';

REVOKE EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid) TO authenticated, service_role;
