-- Wave 55: Reclassify 5 customers from suppliers to customers and move 4 operational expense accounts (transport & rent) out of suppliers
-- Company: 7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_cat_transport uuid;
  v_cat_rent_opex uuid;
BEGIN
  -- 1. Upsert operational expense categories under internal accounts ('employee')
  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'مصاريف تشغيلية - نقل وشحن', 'employee')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_transport;

  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'مصاريف تشغيلية - إيجارات', 'employee')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_rent_opex;

  -- 2. Reclassify 5 customers wrongly placed in suppliers
  UPDATE public.parties
  SET type = 'customer',
      is_collectible = true,
      category_id = NULL,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      'f97bb75d-068b-4da2-a946-e1ea8c1fb1ca', -- سالم صاحب عبدالله باصريح
      '1c12e35e-2d6d-496c-aef9-4623f672aa5e', -- طارق خالد خادم عقيد حوف 780489070
      'bfce5a12-0b11-409e-a058-d8eab6eec712', -- فرج عجلان الصفوة
      '08ffa727-681a-4fb7-a77f-66b867b1f8fa', -- محمد جباز جمعية المعاقين 774175114
      'a810289e-8396-4ebf-a845-81362bd82ddc'  -- منصور العولقي
    );

  -- 3. Move 2 transport/freight offices out of suppliers into operating expenses (transport & shipping)
  UPDATE public.parties
  SET type = 'employee',
      is_collectible = false,
      category_id = v_cat_transport,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      '8abedcc3-1962-4a87-b956-ea6fc2f3dc10', -- ابو سلطان  نقل  عدن 777468429/ صنعا 770471158   بن سالم
      'b47ed98e-6458-41ae-b43e-62b85504cdd1'  -- مكتب  النقل من من عدن - المكلا 775332401/ فرع عدن 779057955
    );

  -- 4. Move 2 operating rent accounts out of suppliers into operating expenses (rents)
  UPDATE public.parties
  SET type = 'employee',
      is_collectible = false,
      category_id = v_cat_rent_opex,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      'a1be0811-bdc8-4188-ba83-b373a8ab214a', -- اجارات المحل +  سحبيات المحل
      '1f5c32af-5eab-4a39-9b07-fdb516d8137f'  -- اجار المستودع بن عقيل
    );
END $$;
