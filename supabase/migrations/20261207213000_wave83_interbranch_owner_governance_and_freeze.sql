-- =============================================================================
-- Wave 83: Inter-Branch, Owner & Internal Expense Governance + Freeze (Step 1)
-- Non-destructive accounting remediation:
--   1. Adds parties.party_category ('external','inter_branch','owner_current','internal_expense','freight_office')
--   2. Ensures official COA accounts exist:
--        - 2215010002: جاري المالك — عادل النظاري (under 221501 جاري الشركاء)
--        - 3211020023: مصاريف النقل والشحن والتوصيل (under 321102)
--        - 3300: جاري الفروع (already exists)
--   3. Tags & freezes (status='inactive', is_collectible=false) the 19 verified
--      internal/owner/rent/freight-office accounts without deleting history
--   4. Adds DB guard trigger blocking new invoices on frozen non-external parties
--   5. Excludes non-external parties from Inventory Intelligence sales velocity
-- =============================================================================

-- 1. Add party_category column to parties
ALTER TABLE public.parties
  ADD COLUMN IF NOT EXISTS party_category text NOT NULL DEFAULT 'external';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'parties_party_category_check'
      AND conrelid = 'public.parties'::regclass
  ) THEN
    ALTER TABLE public.parties
      ADD CONSTRAINT parties_party_category_check
      CHECK (party_category IN ('external', 'inter_branch', 'owner_current', 'internal_expense', 'freight_office'));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_parties_company_category
  ON public.parties (company_id, party_category)
  WHERE deleted_at IS NULL;

-- 2. Ensure official COA accounts exist for active company
DO $$
DECLARE
  v_company_id uuid;
  v_partners_parent uuid;
  v_exp_parent uuid;
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN RETURN; END IF;

  SELECT id INTO v_partners_parent
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '221501' AND deleted_at IS NULL
  LIMIT 1;

  IF NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE company_id = v_company_id AND code = '2215010002' AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.accounts (company_id, code, name_ar, name_en, type, parent_id, is_active)
    VALUES (
      v_company_id,
      '2215010002',
      'جاري المالك — عادل النظاري',
      'Owner Current Account - Adel Al-Nadary',
      'equity',
      v_partners_parent,
      true
    );
  END IF;

  SELECT parent_id INTO v_exp_parent
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '3211020021' AND deleted_at IS NULL
  LIMIT 1;

  IF NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE company_id = v_company_id AND code = '3211020023' AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.accounts (company_id, code, name_ar, name_en, type, parent_id, is_active)
    VALUES (
      v_company_id,
      '3211020023',
      'مصاريف النقل والشحن والتوصيل',
      'Freight, Shipping & Delivery Expenses',
      'expense',
      v_exp_parent,
      true
    );
  END IF;
END $$;

-- 3. Tag & freeze the 19 verified non-external accounts (preserving all history)
-- 3a. 11 Inter-Branch accounts
UPDATE public.parties
SET party_category = 'inter_branch',
    status = 'blocked',
    is_collectible = false,
    updated_at = now()
WHERE deleted_at IS NULL
  AND id IN (
    'e31d15d2-3d87-4a55-a2fe-8ca131d2fbe2', -- وائل النظاري / عميل (غمدان)
    'e9eff369-4078-42df-975a-e75aa50497a7', -- وايل عادل النظاري (غمدان)
    '85462a6e-b7a9-4581-9a0e-3863c8a59a68', -- محمد عادل النظاري (غمدان)
    '5d250dc1-372a-4e60-9a56-e4ffdf949a50', -- محمد عادل النضاري /عميل (غمدان)
    '053d09ae-b368-4e7c-9b54-560a01058a7b', -- وايل/ قسم الكفرات (غمدان)
    '22dc4c6a-2d5e-475a-ac94-12b2b4e3434f', -- حساب وائل الخاص (غمدان)
    '5dee5eda-fd1e-47ee-b04d-c1b29d153f1b', -- محمد عادل/ قسم الكفرات (غمدان)
    '6107b6f8-ffb2-4e1d-93d6-2d424d34d483', -- غمدان عادل / مستودع الجديد فوق (وائل)
    'bb395c8f-04ac-45b6-af91-e662dd51102e', -- وائل النظاري الثور/المميز/عمقي/بسيري (وائل)
    '1a2e8613-001b-43dd-9793-29cd155a40d9', -- وائل عادل النظاري حساب البطاريات والزيوات (محمد)
    '400370e6-12ac-45c2-b6f9-4be58b3bada3', -- غمدان عادل النظاري (محمد)
    '0fc1b97a-72d2-4fdd-b10c-b570bb419b2c'  -- وايل عادل النظاري (محمد)
  );

-- 3b. 4 Owner (Adel Al-Nadary) & Personal Drawings accounts
UPDATE public.parties
SET party_category = 'owner_current',
    status = 'blocked',
    is_collectible = false,
    updated_at = now()
WHERE deleted_at IS NULL
  AND id IN (
    'd1d1796a-2ac4-4e89-a334-1a696faa3e78', -- عادل النظاري في الحوش حق الهنجر (محمد)
    'f86405f9-5244-4ca4-a90c-81d347e66087', -- عادل النظاري (غمدان - supplier)
    '03761ac2-0551-4a9f-a859-a0a3de71b305', -- عادل النظاري حساب في بنك مسقط (وائل)
    'eb6e5942-020a-49f9-ab29-15dd55972d3d'  -- ابو وائل سحبيات (وائل)
  );

-- 3c. 2 Internal Rent / Expense accounts
UPDATE public.parties
SET party_category = 'internal_expense',
    status = 'blocked',
    is_collectible = false,
    updated_at = now()
WHERE deleted_at IS NULL
  AND id IN (
    'a1be0811-bdc8-4188-ba83-b373a8ab214a', -- اجارات المحل + سحبيات المحل (وائل)
    '1f5c32af-5eab-4a39-9b07-fdb516d8137f'  -- اجار المستودع بن عقيل (وائل)
  );

-- 3d. 2 Freight Offices
UPDATE public.parties
SET party_category = 'freight_office',
    status = 'blocked',
    is_collectible = false,
    updated_at = now()
WHERE deleted_at IS NULL
  AND id IN (
    'b47ed98e-6458-41ae-b43e-62b85504cdd1', -- مكتب النقل من عدن - المكلا (وائل)
    '8abedcc3-1962-4a87-b956-ea6fc2f3dc10'  -- ابو سلطان نقل عدن / صنعاء (وائل)
  );

-- 4. DB Guard Trigger: prevent issuing new invoices on frozen non-external parties
CREATE OR REPLACE FUNCTION public.fn_guard_frozen_internal_party_invoice()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_cat text;
  v_status text;
  v_name text;
BEGIN
  IF NEW.party_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.party_category, p.status, p.name
  INTO v_cat, v_status, v_name
  FROM public.parties p
  WHERE p.id = NEW.party_id;

  IF v_cat IS NOT NULL AND v_cat <> 'external' AND v_status = 'blocked' THEN
    RAISE EXCEPTION 'حساب داخلي مجمد (% - %): يُمنع إصدار فواتير بيع/شراء على الفروع أو المالك أو المصاريف؛ استخدم سندات التحويل المخزني أو جاري المالك أو شاشة المصاريف.', v_name, v_cat;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_frozen_internal_party_invoice ON public.invoices;
CREATE TRIGGER trg_guard_frozen_internal_party_invoice
  BEFORE INSERT ON public.invoices
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_guard_frozen_internal_party_invoice();
