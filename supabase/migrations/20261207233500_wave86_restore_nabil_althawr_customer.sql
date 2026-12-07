-- =============================================================================
-- Wave 86: Restore Real Customer 'نبيل صرافة الثور' (Mistakenly Soft-Deleted)
-- Customer 'نبيل صرافة الثور' (id = fa2e84b2-f302-479a-b0b0-f7c9356ee19f) has
-- 63 invoices and 19 payments in فرع وائل النظاري, and was accidentally
-- soft-deleted on 2026-11-14 because his name contains 'صرافة'.
-- =============================================================================

UPDATE public.parties
SET
  deleted_at = NULL,
  status = 'active',
  party_category = 'external',
  is_collectible = true,
  updated_at = NOW()
WHERE id = 'fa2e84b2-f302-479a-b0b0-f7c9356ee19f'
  AND company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NOT NULL;

-- Assign فرع وائل النظاري to 'مؤسسة بامسق فرع الغيضة' (66 active invoices in Wael branch, had branch_id = NULL)
UPDATE public.parties
SET
  branch_id = 'd8771318-20f8-4260-9ac6-e40c3378a5e1',
  updated_at = NOW()
WHERE id = 'f0f3c015-0854-46d7-b0cd-a0ec9dd7fa04'
  AND company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND branch_id IS NULL;
