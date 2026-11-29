-- Wave 57: Reclassify 'ابو حسين المسبحي سنة 2023 م الاجل' from customer to supplier
-- Company: 7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47

UPDATE public.parties
SET type = 'supplier',
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NULL
  AND id = '82cba88f-5c1c-48a0-b7fc-129325b37459';
