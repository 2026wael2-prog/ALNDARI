-- ============================================================================
-- Wave 70B: Eliminate Colliding SQL Function Overloads & Duplicate Triggers
--           Keeps ONE canonical signature per RPC with DEFAULT parameters so
--           PostgREST and SQL callers never hit 42725 / PGRST203 ambiguity.
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

-- 1. Make 4-arg fn_to_base_amount completely self-contained with DEFAULTs, then drop 3-arg overload
DROP FUNCTION IF EXISTS public.fn_to_base_amount(text, numeric, numeric);

CREATE OR REPLACE FUNCTION public.fn_to_base_amount(
  p_currency_code text,
  p_amount numeric,
  p_exchange_rate numeric DEFAULT 1,
  p_base_currency text DEFAULT 'SAR'::text
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT CASE
    WHEN p_amount IS NULL OR p_amount = 0 THEN 0::numeric
    WHEN UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR')))
       = UPPER(TRIM(COALESCE(NULLIF(p_base_currency, ''), 'SAR')))
      THEN ROUND(p_amount, 4)
    WHEN COALESCE(p_exchange_rate, 0) <= 0 THEN ROUND(p_amount, 4)
    WHEN UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), 'SAR'))) = 'YER'
         AND UPPER(TRIM(COALESCE(NULLIF(p_base_currency, ''), 'SAR'))) = 'SAR'
      THEN CASE
        WHEN p_exchange_rate > 1 THEN ROUND(p_amount / p_exchange_rate, 4)
        ELSE ROUND(p_amount * p_exchange_rate, 4)
      END
    ELSE ROUND(p_amount * p_exchange_rate, 4)
  END
$function$;

GRANT EXECUTE ON FUNCTION public.fn_to_base_amount(text, numeric, numeric, text) TO authenticated, service_role;

-- 2. Drop dead/narrow colliding overloads (kept canonical signatures all carry DEFAULTs)
DROP FUNCTION IF EXISTS public.commit_sales_invoice_v2(
  uuid, uuid, uuid, text, date, text, jsonb, jsonb, uuid, text, text, numeric, date, numeric, boolean
);
DROP FUNCTION IF EXISTS public.report_debts(uuid);
DROP FUNCTION IF EXISTS public.report_cash_flow(uuid, date, date);
DROP FUNCTION IF EXISTS public.report_balance_sheet(uuid, date);
DROP FUNCTION IF EXISTS public.get_bonds_stats(uuid, uuid);
DROP FUNCTION IF EXISTS public.get_expense_stats(uuid);
DROP FUNCTION IF EXISTS public.claim_debt_reminders(integer);
DROP FUNCTION IF EXISTS public.fn_canonical_party_currency_balances(uuid, uuid, date);

-- 3. Drop redundant duplicate trigger on public.invoices
--    (trg_block_general_customer_credit already enforces the exact same rule)
DROP TRIGGER IF EXISTS trg_prevent_credit_sale_general_customer ON public.invoices;

COMMIT;
