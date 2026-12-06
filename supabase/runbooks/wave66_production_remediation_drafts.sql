-- ============================================================================
-- RUNBOOK (REVIEW-ONLY — DO NOT AUTO-APPLY WITHOUT OWNER SIGN-OFF & BACKUP)
-- Wave 66/67 Production Accounting Remediation Drafts
-- Purpose: Formal, audit-trailed corrective journal entries & checks for
--          confirmed historical anomalies on dagfjncoullstrhbjssr.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- SECTION A: Inspect & Adjust Today's (2026-12-05) YER-COGS Explosion (6009, 6011)
--            Never deletes posted JEs — reverses only the inflated COGS lines
--            with an explicit formal adjustment JE.
-- ----------------------------------------------------------------------------
-- 1. Preview affected lines first:
SELECT i.id AS invoice_id, i.invoice_number, i.currency_code, i.exchange_rate,
       ii.id AS item_id, ii.quantity, ii.cost_price AS stored_cost_price,
       p.cost_price AS catalog_cost_sar,
       je.id AS je_id, je.entry_number, jel.debit_amount, jel.credit_amount
FROM public.invoices i
JOIN public.invoice_items ii ON ii.invoice_id = i.id
LEFT JOIN public.products p ON p.id = ii.product_id
JOIN public.journal_entries je ON je.reference_id = i.id AND je.status = 'posted' AND je.reversed_by_je_id IS NULL
JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
JOIN public.accounts a ON a.id = jel.account_id
WHERE i.invoice_number IN ('6009', '6011')
  AND i.issue_date = '2026-12-05'
  AND a.code IN ('5100', '1200');

-- 2. Draft corrective JE template (to be executed inside BEGIN; ... COMMIT; only after owner approval):
--    For invoice 6009 (168,000 SAR COGS posted vs ~168 SAR actual) & 6011 (36,000 SAR vs ~50.68 SAR):
--    Debit 1200 (المخزون) / Credit 5100 (تكلفة المبيعات) for the exact verified overstatement.

-- ----------------------------------------------------------------------------
-- SECTION B: Forensic Verification of the 25 Payments Without JEs (esp. 2026-11-13)
-- ----------------------------------------------------------------------------
SELECT p.id, p.payment_number, p.type, p.payment_date, p.amount, p.currency_code,
       p.exchange_rate, p.party_id, pa.name AS party_name, p.account_id, p.notes
FROM public.payments p
LEFT JOIN public.parties pa ON pa.id = p.party_id
WHERE COALESCE(p.status, 'posted') NOT IN ('draft', 'void', 'cancelled')
  AND p.deleted_at IS NULL
  AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = p.id AND je.status = 'posted' AND je.deleted_at IS NULL
  )
ORDER BY p.payment_date DESC;
-- NOTE: Confirm with owner whether W-V2026-3488-3 (170,010.80 SAR), W-V2026-7569-4 (18,979.95 SAR),
--       W-V2026-7571-4 (770,000 YER), W-V2026-3487-3 (940,700 YER), W-V2026-7570-4 (287,750 YER)
--       were already captured in an Al-Mizan opening/summary JE before generating missing JEs!

-- ----------------------------------------------------------------------------
-- SECTION C: FY 2025 Closing Template (after verifying Wave 66 fn_close_fiscal_year)
-- ----------------------------------------------------------------------------
-- Note: 2025 is marked is_closed = true with closed_at = NULL and +1,943,022.97 SAR unclosed net profit.
-- Owner sign-off required to temporarily unlock 2025 under super_admin/owner and run:
-- SELECT public.fn_close_fiscal_year('0898d4ad-3fbf-5a4b-9c65-aca2b6a31ab2');

-- ----------------------------------------------------------------------------
-- SECTION D: Non-Commercial Accounts in party_opening_balances & Cross-Branch Docs
-- ----------------------------------------------------------------------------
SELECT o.id, p.name, p.type, o.currency_code, o.amount, o.direction
FROM public.party_opening_balances o
JOIN public.parties p ON p.id = o.party_id
WHERE p.name ~* '(صندوق|بضاعة|صرافة)';

SELECT b_inv.name AS doc_branch, b_party.name AS party_branch, COUNT(*) AS doc_count,
       ROUND(SUM(i.total_amount)::numeric, 2) AS sum_base
FROM public.invoices i
JOIN public.parties p ON p.id = i.party_id
JOIN public.branches b_inv ON b_inv.id = i.branch_id
JOIN public.branches b_party ON b_party.id = p.branch_id
WHERE i.branch_id <> p.branch_id AND i.deleted_at IS NULL AND i.status NOT IN ('void', 'cancelled')
GROUP BY 1, 2
ORDER BY doc_count DESC;
