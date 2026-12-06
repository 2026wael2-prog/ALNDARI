-- ============================================================================
-- MANUAL OPERATOR RUNBOOK — DO NOT PLACE IN supabase/migrations/
-- Purpose: Diagnose and repair ledger records affected by Wave 63 defects
--          (C1: status='reversed' JEs excluded from reports, C2: edited bonds/
--           invoices missing reposted JEs, C3: foreign-currency COGS double-
--           conversion, H3: auto-posted bond JEs with fiscal_year_id IS NULL).
-- Prerequisite: Apply 20261205000001_wave64_fix_reversals_edits_cogs_and_fx.sql
--               BEFORE running Section 2.
-- Usage:
--   1. Run Section 1 (Read-Only Diagnostics) first and review all affected rows.
--   2. Inspect any rows returned in Q2 (missing reposted JEs) and Q3 (FX COGS).
--   3. Only after reviewing diagnostics, run Section 2 inside a verified DB
--      snapshot/backup window.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- SECTION 1: READ-ONLY DIAGNOSTICS (SAFE TO RUN ANYTIME)
-- ----------------------------------------------------------------------------

-- Q1 (C1): Posted JEs whose status was mutated to 'reversed' under Wave 63
--          along with their matching reversal JEs.
SELECT
  orig.id                AS original_je_id,
  orig.company_id,
  orig.entry_number      AS original_entry_number,
  orig.entry_date        AS original_entry_date,
  orig.reference_type    AS original_ref_type,
  orig.reference_id,
  orig.status            AS original_status,
  rev.id                 AS reversal_je_id,
  rev.entry_number       AS reversal_entry_number,
  rev.reference_type     AS reversal_ref_type,
  rev.created_at         AS reversal_created_at
FROM public.journal_entries orig
LEFT JOIN public.journal_entries rev
  ON rev.reference_id = orig.reference_id
 AND rev.company_id = orig.company_id
 AND rev.deleted_at IS NULL
 AND rev.status = 'posted'
 AND rev.reference_type LIKE '%reversal%'
 AND rev.created_at >= orig.updated_at - INTERVAL '5 seconds'
WHERE orig.status = 'reversed'
  AND orig.deleted_at IS NULL
ORDER BY orig.company_id, orig.entry_date DESC, orig.created_at DESC;

-- Q2 (C2): Active posted payments/invoices updated since 2026-12-01 that have
--          a reversal JE but NO active un-reversed posted JE.
SELECT
  'payment' AS doc_kind,
  p.id      AS doc_id,
  p.company_id,
  p.payment_number AS doc_number,
  p.payment_date   AS doc_date,
  p.amount,
  p.currency_code,
  p.updated_at
FROM public.payments p
WHERE p.deleted_at IS NULL
  AND p.status = 'posted'
  AND p.updated_at >= TIMESTAMPTZ '2026-12-01 00:00:00+00'
  AND EXISTS (
    SELECT 1 FROM public.journal_entries je_rev
    WHERE je_rev.reference_id = p.id
      AND je_rev.company_id = p.company_id
      AND je_rev.deleted_at IS NULL
      AND je_rev.reference_type IN ('receipt_bond_reversal', 'payment_bond_reversal', 'transfer_bond_reversal')
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries je_act
    WHERE je_act.reference_id = p.id
      AND je_act.company_id = p.company_id
      AND je_act.deleted_at IS NULL
      AND je_act.status = 'posted'
      AND je_act.reversed_by_je_id IS NULL
      AND je_act.reference_type IN ('receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher')
  )
UNION ALL
SELECT
  'invoice' AS doc_kind,
  i.id      AS doc_id,
  i.company_id,
  i.invoice_number AS doc_number,
  i.issue_date     AS doc_date,
  i.total_amount   AS amount,
  i.currency_code,
  i.updated_at
FROM public.invoices i
WHERE i.deleted_at IS NULL
  AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
  AND i.updated_at >= TIMESTAMPTZ '2026-12-01 00:00:00+00'
  AND EXISTS (
    SELECT 1 FROM public.journal_entries je_rev
    WHERE je_rev.reference_id = i.id
      AND je_rev.company_id = i.company_id
      AND je_rev.deleted_at IS NULL
      AND je_rev.reference_type IN ('invoice_edit_reversal', 'sales_invoice_edit_reversal', 'invoice_reversal')
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries je_act
    WHERE je_act.reference_id = i.id
      AND je_act.company_id = i.company_id
      AND je_act.deleted_at IS NULL
      AND je_act.status = 'posted'
      AND je_act.reversed_by_je_id IS NULL
      AND je_act.reference_type IN ('invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return')
  )
ORDER BY company_id, updated_at DESC;

-- Q3 (C3): Foreign-currency invoices since 2026-12-01 where GL COGS diverges from
--          SUM(invoice_items.quantity * invoice_items.cost_price).
SELECT
  i.id AS invoice_id,
  i.company_id,
  i.invoice_number,
  i.type,
  i.issue_date,
  i.currency_code,
  i.exchange_rate,
  ROUND(COALESCE((
    SELECT SUM(ii.quantity * COALESCE(ii.cost_price, 0))
    FROM public.invoice_items ii
    WHERE ii.invoice_id = i.id
  ), 0), 2) AS expected_base_cogs,
  ROUND(COALESCE((
    SELECT SUM(CASE WHEN i.type = 'sale' THEN jel.debit_amount ELSE jel.credit_amount END)
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
    JOIN public.accounts a ON a.id = jel.account_id
    WHERE je.reference_id = i.id
      AND je.company_id = i.company_id
      AND je.status = 'posted'
      AND je.reversed_by_je_id IS NULL
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND (a.code LIKE '5100%' OR a.code LIKE 'MZ-5%')
  ), 0), 2) AS posted_gl_cogs
FROM public.invoices i
WHERE i.deleted_at IS NULL
  AND i.type IN ('sale', 'sale_return', 'return_sale')
  AND i.status IN ('posted', 'confirmed', 'paid', 'partially_paid')
  AND UPPER(TRIM(COALESCE(i.currency_code, 'SAR'))) <> 'SAR'
  AND i.created_at >= TIMESTAMPTZ '2026-12-01 00:00:00+00'
GROUP BY i.id
HAVING ABS(
  ROUND(COALESCE((
    SELECT SUM(ii.quantity * COALESCE(ii.cost_price, 0))
    FROM public.invoice_items ii WHERE ii.invoice_id = i.id
  ), 0), 2)
  -
  ROUND(COALESCE((
    SELECT SUM(CASE WHEN i.type = 'sale' THEN jel.debit_amount ELSE jel.credit_amount END)
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
    JOIN public.accounts a ON a.id = jel.account_id
    WHERE je.reference_id = i.id
      AND je.company_id = i.company_id
      AND je.status = 'posted'
      AND je.reversed_by_je_id IS NULL
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND (a.code LIKE '5100%' OR a.code LIKE 'MZ-5%')
  ), 0), 2)
) > 0.05;

-- Q4 (H3): Posted bond JEs with NULL fiscal_year_id
SELECT
  je.id,
  je.company_id,
  je.entry_number,
  je.entry_date,
  je.reference_type,
  je.reference_id
FROM public.journal_entries je
WHERE je.deleted_at IS NULL
  AND je.status = 'posted'
  AND je.fiscal_year_id IS NULL
  AND je.reference_type IN ('receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher')
ORDER BY je.company_id, je.entry_date DESC;


-- ----------------------------------------------------------------------------
-- SECTION 2: TRANSACTION-GUARDED REPAIR BLOCK (COMMENTED OUT FOR SAFETY)
-- Uncomment and execute manually ONLY after reviewing Section 1 output and
-- confirming Wave 64 migration has already been applied.
-- ----------------------------------------------------------------------------
/*
BEGIN;

-- 2.1 Restore status='posted' on Wave 63 'reversed' JEs and link reversed_by_je_id
SELECT set_config('app.repairing_wave63', 'true', true);
SELECT set_config('app.rpc_authorized', 'true', true);

WITH paired AS (
  SELECT DISTINCT ON (orig.id)
    orig.id AS orig_id,
    rev.id  AS rev_id
  FROM public.journal_entries orig
  JOIN public.journal_entries rev
    ON rev.reference_id = orig.reference_id
   AND rev.company_id = orig.company_id
   AND rev.deleted_at IS NULL
   AND rev.status = 'posted'
   AND rev.reference_type LIKE '%reversal%'
   AND rev.created_at >= orig.updated_at - INTERVAL '10 seconds'
  WHERE orig.status = 'reversed'
    AND orig.deleted_at IS NULL
  ORDER BY orig.id, rev.created_at ASC
)
UPDATE public.journal_entries orig
SET status = 'posted',
    reversed_by_je_id = paired.rev_id,
    updated_at = now()
FROM paired
WHERE orig.id = paired.orig_id;

SELECT set_config('app.repairing_wave63', 'false', true);

-- 2.2 Backfill fiscal_year_id on posted JEs where it was omitted
UPDATE public.journal_entries je
SET fiscal_year_id = (
  SELECT fy.id
  FROM public.fiscal_years fy
  WHERE fy.company_id = je.company_id
    AND je.entry_date BETWEEN fy.start_date AND fy.end_date
  ORDER BY fy.start_date DESC
  LIMIT 1
)
WHERE je.fiscal_year_id IS NULL
  AND je.status IN ('draft', 'posted')
  AND je.deleted_at IS NULL;

-- Note: For posted JEs missing fiscal_year_id or missing reposted JEs from Q2,
-- trigger a clean repost by touching the source payment/invoice only after
-- Wave 64 triggers are live (e.g., via fn_reverse_journal_entries + update).

-- 2.3 Run canonical consistency audit across all companies
SELECT c.id AS company_id, c.name_ar, public.audit_accounting_consistency(c.id) AS audit_result
FROM public.companies c;

COMMIT;
*/
