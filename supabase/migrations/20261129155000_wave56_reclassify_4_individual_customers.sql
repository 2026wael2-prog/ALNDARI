-- Wave 56: Reclassify 4 individual accounts from supplier to customer
-- Company: 7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47

UPDATE public.parties
SET type = 'customer',
    is_collectible = true,
    category_id = NULL,
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NULL
  AND id IN (
    '4a2f9384-3ce9-4207-a956-05b7e813e4c1', -- جازع قاسم احمد صالح
    '755c7031-1c2c-4383-8b30-539bd701c5e6', -- عبد العزيز منصور عبد الرازق العبسي
    '6dcaa58f-e11a-4aa1-86ea-fb45dcf75fc9', -- مبارك ثابن ناشر الطبله
    '38b09fd7-5261-4245-ad3c-edadfe9d9588'  -- محمد عبدلله علي الدوح
  );
