-- Wave 53: Clean up misclassified customers/suppliers and disable auto-promotion to 'both'
-- Company: 7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47

-- 1. Harden fn_auto_sync_party_role_from_invoice so single/accidental/draft/void invoices
--    never silently mutate a party's role to 'both'. Party role is explicitly managed by
--    the accountant in public.parties.
CREATE OR REPLACE FUNCTION public.fn_auto_sync_party_role_from_invoice()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  -- Intentionally no-op: party classification ('customer', 'supplier', 'both', 'employee')
  -- is explicitly controlled in public.parties and must not be auto-mutated by invoices.
  RETURN NEW;
END;
$function$;

-- 2A. Explicit special-case reclassifications confirmed with the owner
-- Company owner: remove from Customers & Suppliers lists and mark non-collectible
UPDATE public.parties
SET type = 'employee',
    is_collectible = false,
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NULL
  AND id = 'cbf7e35e-8f2f-49ba-bb52-ca8ebaacc474';

-- Rent accounts: classify as supplier (payables/rent tracker), non-collectible
UPDATE public.parties
SET type = 'supplier',
    is_collectible = false,
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NULL
  AND id IN (
    'a1be0811-bdc8-4188-ba83-b373a8ab214a', -- اجارات المحل +  سحبيات المحل
    '1f5c32af-5eab-4a39-9b07-fdb516d8137f'  -- اجار المستودع بن عقيل
  );

-- General cash customer: remove from Suppliers while keeping non-collectible
UPDATE public.parties
SET type = 'customer',
    is_collectible = false,
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NULL
  AND id = 'eda8f341-2354-4fae-9cce-5c02637f14b3';

-- 2B. Suppliers wrongly entered as 'customer' with zero sales
UPDATE public.parties
SET type = 'supplier',
    updated_at = NOW()
WHERE company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND deleted_at IS NULL
  AND id IN (
    'fe0668ca-af01-4484-819a-1fd8142f998d', -- الشاعر وكيل كنويس تركي- بلال احمد قاسم عساف
    'aa607dae-7951-48cf-ae9f-24dfd0bd9442', -- وكيل زيزو بالمكلا / سالم سعيد سالم باحشوان /712481375
    '7be0896e-9740-40f6-a4e2-913c2707fe7b'  -- شركة المحضار
  );

-- 2C. Convert all remaining 'both' parties to their primary role based on non-void/non-draft invoice activity
WITH inv_stats AS (
  SELECT
    i.party_id,
    COUNT(*) FILTER (WHERE i.type IN ('sale', 'return_sale')) AS sale_cnt,
    COUNT(*) FILTER (WHERE i.type IN ('purchase', 'purchase_return', 'return_purchase')) AS purch_cnt,
    COALESCE(SUM(CASE WHEN i.type = 'sale' THEN i.total_amount ELSE 0 END), 0) AS sale_base,
    COALESCE(SUM(CASE WHEN i.type = 'purchase' THEN i.total_amount ELSE 0 END), 0) AS purch_base
  FROM public.invoices i
  WHERE i.company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
    AND i.deleted_at IS NULL
    AND i.status NOT IN ('void', 'cancelled', 'draft')
  GROUP BY i.party_id
),
resolved AS (
  SELECT
    p.id,
    CASE
      WHEN COALESCE(s.purch_cnt, 0) > 0 AND COALESCE(s.sale_cnt, 0) = 0 THEN 'supplier'
      WHEN COALESCE(s.sale_cnt, 0) > 0 AND COALESCE(s.purch_cnt, 0) = 0 THEN 'customer'
      WHEN COALESCE(s.purch_base, 0) > COALESCE(s.sale_base, 0) THEN 'supplier'
      ELSE 'customer'
    END AS target_type
  FROM public.parties p
  LEFT JOIN inv_stats s ON s.party_id = p.id
  WHERE p.company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
    AND p.deleted_at IS NULL
    AND p.type = 'both'
)
UPDATE public.parties p
SET type = r.target_type,
    updated_at = NOW()
FROM resolved r
WHERE p.id = r.id
  AND p.company_id = '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47'
  AND p.deleted_at IS NULL;
