-- Wave 54: Classify owner, construction drawings, exchange/bank accounts, inter-branch accounts, and rent accounts
-- Company: 7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_cat_owner uuid;
  v_cat_exchange uuid;
  v_cat_branch_cust uuid;
  v_cat_branch_supp uuid;
  v_cat_rent uuid;
BEGIN
  -- 1. Upsert canonical categories so every special account has a clear label in UI and reports
  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'المالك والمسحوبات', 'employee')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_owner;

  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'حسابات الصرافة والبنوك', 'employee')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_exchange;

  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'فروع الشركة (مبيعات داخلية)', 'customer')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_branch_cust;

  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'فروع الشركة (مشتريات داخلية)', 'supplier')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_branch_supp;

  INSERT INTO public.party_categories (company_id, name, type)
  VALUES (v_company_id, 'الإيجارات', 'supplier')
  ON CONFLICT (company_id, name) DO UPDATE
    SET type = EXCLUDED.type, deleted_at = NULL, updated_at = NOW()
  RETURNING id INTO v_cat_rent;

  -- 2A. Owner & Owner Drawings (including construction drawings for حوش الهنجر & Wael personal drawings)
  UPDATE public.parties
  SET type = 'employee',
      is_collectible = false,
      category_id = v_cat_owner,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      'cbf7e35e-8f2f-49ba-bb52-ca8ebaacc474', -- عادل النظاري (مالك الشركة)
      'd1d1796a-2ac4-4e89-a334-1a696faa3e78', -- عادل النظاري في الحوش حق الهنجر (سحبيات المالك لبناء مستودع حوش الهنجر)
      'b6c9b009-10d7-4b65-a432-72eb082956b7', -- حساب وائل الخاص
      'eb6e5942-020a-49f9-ab29-15dd55972d3d'  -- ابو وائل سحبيات
    );

  -- 2B. Exchange & Bank Accounts
  UPDATE public.parties
  SET type = 'employee',
      is_collectible = false,
      category_id = v_cat_exchange,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      '03761ac2-0551-4a9f-a859-a0a3de71b305', -- عادل النظاري حساب في بنك مسقط رقم الحساب 71149018
      'bb395c8f-04ac-45b6-af91-e662dd51102e'  -- وائل النظاري الثور 2311665 المميز 765854 وعمقي 254225083 بسيري 23881446
    );

  -- 2C. Inter-branch Internal Customer Accounts (sales/transfers between branches — excluded from collectible debt)
  UPDATE public.parties
  SET type = 'customer',
      is_collectible = false,
      category_id = v_cat_branch_cust,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      'fd9fd255-9a98-45ed-832c-a3580dc32aa2', -- وائل النظاري / عميل
      '08cb586f-7a16-49ed-8b66-dea9ddad6a65', -- وايل/ قسم الكفرات
      '1a2e8613-001b-43dd-9793-29cd155a40d9', -- وائل عادل النظاري حساب البطاريات والزيوات
      '0fc1b97a-72d2-4fdd-b10c-b570bb419b2c', -- وايل عادل النظاري (فرع محمد)
      '9c910494-fc4e-4286-ba4a-decfcd89d9a9', -- محمد عادل النضاري /عميل
      '50de6204-735a-4e50-9024-3079eee3ec35', -- محمد عادل/ قسم الكفرات
      '250e209a-f02b-4752-968f-0eb9c48c9e8d', -- محمد عادل - المحل
      '6107b6f8-ffb2-4e1d-93d6-2d424d34d483', -- غمدان عادل / مستودع الجديد فوق
      '400370e6-12ac-45c2-b6f9-4be58b3bada3'  -- غمدان عادل النظاري
    );

  -- 2D. Inter-branch Internal Supplier Accounts (purchases/transfers between branches)
  UPDATE public.parties
  SET type = 'supplier',
      is_collectible = false,
      category_id = v_cat_branch_supp,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      '67bcdfd6-d6ed-4315-8a35-e4ab85bb7516', -- وايل عادل النظاري (فرع غمدان)
      'e0b8eccb-f63b-4172-9208-ab1f59e7f1af'  -- محمد عادل النظاري (فرع غمدان)
    );

  -- 2E. Rent Accounts
  UPDATE public.parties
  SET type = 'supplier',
      is_collectible = false,
      category_id = v_cat_rent,
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND deleted_at IS NULL
    AND id IN (
      'a1be0811-bdc8-4188-ba83-b373a8ab214a', -- اجارات المحل +  سحبيات المحل
      '1f5c32af-5eab-4a39-9b07-fdb516d8137f'  -- اجار المستودع بن عقيل
    );
END $$;
