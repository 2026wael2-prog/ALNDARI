-- ============================================================================
-- Wave 76: Per-Branch Rent Landlords, Unified Expense Categories & Owner Drawings Isolation
-- ============================================================================
-- 1. Adds branch_id, category_group, default_amount, default_currency, is_archived
--    to public.expense_categories so each branch has isolated rent landlord(s)
--    while sharing standard payroll, operating, freight, and owner_draw categories.
-- 2. Creates clean expense sub-accounts for B1 Bin Aqeel rent & GN Adel Al-Nadary rent.
-- 3. Archives the mixed "إيجارات المحل والسحبيات" (MZ-121556) category for new entries
--    without mutating any posted historical journal entries.
-- 4. Updates get_unified_expenses & get_unified_expense_stats to expose category_group
--    and keep owner drawings (equity) strictly separate from operating expenses.
-- ============================================================================

ALTER TABLE public.expense_categories
  ADD COLUMN IF NOT EXISTS branch_id uuid NULL REFERENCES public.branches(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS category_group text NOT NULL DEFAULT 'operating',
  ADD COLUMN IF NOT EXISTS default_amount numeric(14,2) NULL,
  ADD COLUMN IF NOT EXISTS default_currency text NULL,
  ADD COLUMN IF NOT EXISTS is_archived boolean NOT NULL DEFAULT false;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_expense_categories_group'
      AND conrelid = 'public.expense_categories'::regclass
  ) THEN
    ALTER TABLE public.expense_categories
      ADD CONSTRAINT chk_expense_categories_group
      CHECK (category_group IN ('rent', 'payroll', 'operating', 'freight', 'owner_draw'));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_expense_categories_company_branch
  ON public.expense_categories (company_id, branch_id)
  WHERE deleted_at IS NULL AND is_archived = false;

-- ============================================================================
-- Seed / standardize accounts and categories for Al-Nadary company
-- ============================================================================
DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_b1_id uuid := 'd8771318-20f8-4260-9ac6-e40c3378a5e1'; -- فرع وائل النظاري
  v_gn_id uuid := '9c2e5d71-3a8f-4b6c-8d24-1e7f0a9b6c58'; -- فرع غمدان
  v_rent_parent_id uuid;
  v_acc_b1_bin_aqeel uuid;
  v_acc_b1_shop_rent uuid;
  v_acc_gn_adel_rent uuid;
  v_acc_salaries uuid;
  v_acc_utilities uuid;
  v_acc_owner_draw uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.companies WHERE id = v_company_id) THEN
    RETURN;
  END IF;

  -- Parent of rent expense accounts (same parent as 3211020003 الايجارات)
  SELECT parent_id INTO v_rent_parent_id
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '3211020003' AND deleted_at IS NULL
  LIMIT 1;

  -- 1) Clean expense sub-account for B1 Bin Aqeel warehouse rent (replacing asset MZ-1211209 for future entries)
  SELECT id INTO v_acc_b1_bin_aqeel
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '3211020021' AND deleted_at IS NULL
  LIMIT 1;

  IF v_acc_b1_bin_aqeel IS NULL THEN
    INSERT INTO public.accounts (company_id, code, name_ar, type, parent_id, currency_code, is_system, is_active, allow_posting)
    VALUES (v_company_id, '3211020021', 'إيجار محل ومستودع بن عقيل — فرع وائل', 'expense', v_rent_parent_id, 'SAR', true, true, true)
    RETURNING id INTO v_acc_b1_bin_aqeel;
  END IF;

  -- 2) Clean expense sub-account for GN Adel Al-Nadary shop + warehouse rent (2,000 SAR/month)
  SELECT id INTO v_acc_gn_adel_rent
  FROM public.accounts
  WHERE company_id = v_company_id AND code = '3211020022' AND deleted_at IS NULL
  LIMIT 1;

  IF v_acc_gn_adel_rent IS NULL THEN
    INSERT INTO public.accounts (company_id, code, name_ar, type, parent_id, currency_code, is_system, is_active, allow_posting)
    VALUES (v_company_id, '3211020022', 'إيجار محل ومخزن فرع غمدان — عادل النظاري', 'expense', v_rent_parent_id, 'SAR', true, true, true)
    RETURNING id INTO v_acc_gn_adel_rent;
  END IF;

  -- Lookup existing canonical accounts
  SELECT id INTO v_acc_b1_shop_rent FROM public.accounts WHERE company_id = v_company_id AND code = '3211020011' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_salaries FROM public.accounts WHERE company_id = v_company_id AND code = 'MZ-31006' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_utilities FROM public.accounts WHERE company_id = v_company_id AND code = 'MZ-31001' AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_acc_owner_draw FROM public.accounts WHERE company_id = v_company_id AND code = 'MZ-2112' AND deleted_at IS NULL LIMIT 1;

  -- A) Fix B1 Bin Aqeel rent category: point to expense account 3211020021 and scope to B1
  UPDATE public.expense_categories
  SET account_id = v_acc_b1_bin_aqeel,
      branch_id = v_b1_id,
      category_group = 'rent',
      is_archived = false,
      description = 'إيجار محل ومستودع بن عقيل (خاص بفرع وائل)'
  WHERE company_id = v_company_id
    AND id = '2831ee47-8452-4abc-90b0-40390172ed91';

  -- B) Archive mixed category "إيجارات المحل والسحبيات" (MZ-121556) so new entries never mix rent + owner drawings
  UPDATE public.expense_categories
  SET category_group = 'rent',
      is_archived = true,
      description = 'مؤرشف — كان يخلط إيجارات المحل بسحبيات المالك (القيود التاريخية محفوظة)'
  WHERE company_id = v_company_id
    AND id = '6571e69f-b011-4303-8d16-efc58f84e5ae';

  -- C) Ensure B1 main shop rent category exists (scoped to B1)
  IF v_acc_b1_shop_rent IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories
    WHERE company_id = v_company_id AND branch_id = v_b1_id AND name = 'إيجار محل فرع وائل' AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.expense_categories (company_id, branch_id, name, description, color, is_system, account_id, category_group)
    VALUES (v_company_id, v_b1_id, 'إيجار محل فرع وائل', 'إيجار المحل الرئيسي لفرع وائل', '#4f46e5', true, v_acc_b1_shop_rent, 'rent');
  END IF;

  -- D) Ensure GN rent category exists: عادل النظاري (العمارة مع المخزن بـ 2,000 ر.س) scoped strictly to GN
  IF v_acc_gn_adel_rent IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories
    WHERE company_id = v_company_id AND branch_id = v_gn_id AND account_id = v_acc_gn_adel_rent AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.expense_categories (
      company_id, branch_id, name, description, color, is_system, account_id, category_group, default_amount, default_currency
    ) VALUES (
      v_company_id, v_gn_id,
      'إيجار محل ومخزن غمدان — عادل النظاري',
      'إيجار المحل الرئيسي والمخزن في العمارة من المؤجر عادل النظاري (2,000 ر.س شهرياً)',
      '#6366f1', true, v_acc_gn_adel_rent, 'rent', 2000.00, 'SAR'
    );
  END IF;

  -- E) Tag existing general categories with clean category_group
  UPDATE public.expense_categories
  SET category_group = 'payroll', branch_id = NULL
  WHERE company_id = v_company_id AND id = '0b7614c8-eca7-4db5-ba70-5aaa9dc25087'; -- مصروفات عمال

  UPDATE public.expense_categories
  SET category_group = 'freight', branch_id = NULL
  WHERE company_id = v_company_id AND id = 'ac7269fd-6892-4805-a24f-7731727a21b7'; -- نقل ومواصلات

  UPDATE public.expense_categories
  SET category_group = 'operating', branch_id = NULL
  WHERE company_id = v_company_id
    AND id IN (
      'aa8fbaa4-b931-4bff-9174-961c1b3a5fb6', -- أجور الحوالات والعمولات
      '47af661a-f6fe-4d36-866b-9481cd55304d', -- صيانة المحل
      '674d1c5c-b80f-4a6a-9856-5bdd1e802be4', -- مصاريف المحل
      '43737daf-3552-43e6-bffa-ce0310942af8', -- مصاريف متنوعة
      'e5780d4d-4cf5-427e-bcff-6f59524c7f73'  -- مصاريف يومية
    );

  -- F) Insert missing standard general categories
  IF v_acc_salaries IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories
    WHERE company_id = v_company_id AND account_id = v_acc_salaries AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.expense_categories (company_id, branch_id, name, description, color, is_system, account_id, category_group)
    VALUES (v_company_id, NULL, 'رواتب وأجور الموظفين', 'الرواتب الشهرية وأجور العمال والموظفين', '#d97706', true, v_acc_salaries, 'payroll');
  END IF;

  IF v_acc_utilities IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories
    WHERE company_id = v_company_id AND account_id = v_acc_utilities AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.expense_categories (company_id, branch_id, name, description, color, is_system, account_id, category_group)
    VALUES (v_company_id, NULL, 'كهرباء وماء وإنترنت', 'فواتير الكهرباء والماء والاتصالات والإنترنت للمحل', '#eab308', true, v_acc_utilities, 'operating');
  END IF;

  IF v_acc_owner_draw IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories
    WHERE company_id = v_company_id AND account_id = v_acc_owner_draw AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.expense_categories (company_id, branch_id, name, description, color, is_system, account_id, category_group)
    VALUES (v_company_id, NULL, 'مسحوبات المالك (جاري المالك)', 'المسحوبات والمصاريف الشخصية لمالك الشركة — تُرحَّل على حقوق الملكية ولا تدخل في قائمة الدخل', '#0f766e', true, v_acc_owner_draw, 'owner_draw');
  END IF;
END $$;

-- ============================================================================
-- Update get_unified_expenses (Zero SQL Overloads: drop exact signature first)
-- ============================================================================
DROP FUNCTION IF EXISTS public.get_unified_expenses(uuid, uuid, date, date);

CREATE OR REPLACE FUNCTION public.get_unified_expenses(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS TABLE(
  id text,
  category_id uuid,
  category_name text,
  category_group text,
  voucher_number text,
  description text,
  amount numeric,
  currency_code text,
  exchange_rate numeric,
  expense_date text,
  status text,
  payment_method text,
  created_at timestamp with time zone,
  branch_id uuid,
  is_journal_sourced boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  RETURN QUERY
  WITH all_records AS (
    SELECT
      e.id::text AS id,
      e.category_id,
      COALESCE(ec.name, 'غير مصنف') AS category_name,
      COALESCE(ec.category_group, 'operating') AS category_group,
      e.voucher_number,
      e.description,
      e.amount,
      UPPER(TRIM(COALESCE(e.currency_code, 'SAR'))) AS currency_code,
      COALESCE(e.exchange_rate, 1)::numeric AS exchange_rate,
      e.expense_date::text AS expense_date,
      e.status,
      COALESCE(e.payment_method, 'cash') AS payment_method,
      e.created_at,
      e.branch_id,
      false AS is_journal_sourced
    FROM public.expenses e
    LEFT JOIN public.expense_categories ec ON ec.id = e.category_id
    WHERE e.company_id = p_company_id
      AND e.deleted_at IS NULL
      AND e.status IN ('posted', 'paid')
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND (p_date_from IS NULL OR e.expense_date >= p_date_from)
      AND (p_date_to IS NULL OR e.expense_date <= p_date_to)

    UNION ALL

    SELECT
      'jel_' || jel.id::text AS id,
      COALESCE(ec.id, rent_credit.account_id, a.id) AS category_id,
      COALESCE(ec.name, rent_credit.account_name, a.name_ar, 'مصروف تشغيلي') AS category_name,
      COALESCE(
        ec.category_group,
        CASE
          WHEN a.type = 'equity' THEN 'owner_draw'
          WHEN a.code IN ('3211020003', '3211020011', '3211020021', '3211020022', 'MZ-1211209', 'MZ-121556') THEN 'rent'
          WHEN a.code IN ('MZ-31006', '3211010008') THEN 'payroll'
          WHEN a.code IN ('MZ-31009', 'MZ-1210819', 'MZ-1211246') THEN 'freight'
          ELSE 'operating'
        END
      ) AS category_group,
      COALESCE(p.payment_number, 'JV-' || je.entry_number::text, '---') AS voucher_number,
      COALESCE(NULLIF(TRIM(jel.description), ''), NULLIF(TRIM(p.notes), ''), NULLIF(TRIM(je.description), ''), a.name_ar, 'مصروف تشغيلي') AS description,
      CASE
        WHEN UPPER(TRIM(COALESCE(jel.currency_code, 'SAR'))) <> 'SAR'
             AND COALESCE(jel.foreign_amount, 0) > 0
             AND COALESCE(jel.exchange_rate, 0) > 0
        THEN ROUND(jel.foreign_amount::numeric, 2)
        ELSE ROUND((jel.debit_amount - jel.credit_amount)::numeric, 4)
      END AS amount,
      CASE
        WHEN UPPER(TRIM(COALESCE(jel.currency_code, 'SAR'))) <> 'SAR'
             AND COALESCE(jel.foreign_amount, 0) > 0
             AND COALESCE(jel.exchange_rate, 0) > 0
        THEN UPPER(TRIM(jel.currency_code))
        ELSE 'SAR'
      END AS currency_code,
      CASE
        WHEN UPPER(TRIM(COALESCE(jel.currency_code, 'SAR'))) <> 'SAR'
             AND COALESCE(jel.foreign_amount, 0) > 0
             AND COALESCE(jel.exchange_rate, 0) > 0
        THEN jel.exchange_rate::numeric
        ELSE 1::numeric
      END AS exchange_rate,
      je.entry_date::text AS expense_date,
      'posted' AS status,
      COALESCE(p.payment_method, 'cash') AS payment_method,
      jel.created_at,
      COALESCE(jel.branch_id, je.branch_id) AS branch_id,
      true AS is_journal_sourced
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON jel.journal_entry_id = je.id
    JOIN public.accounts a ON jel.account_id = a.id
    LEFT JOIN public.payments p
      ON je.reference_id = p.id
     AND COALESCE(je.reference_type, '') IN ('voucher', 'payment')
     AND p.deleted_at IS NULL
    LEFT JOIN LATERAL (
      SELECT cr.account_id, ca.name_ar AS account_name
      FROM public.journal_entry_lines cr
      JOIN public.accounts ca ON ca.id = cr.account_id
      WHERE cr.journal_entry_id = je.id
        AND cr.id <> jel.id
        AND cr.deleted_at IS NULL
        AND COALESCE(cr.credit_amount, 0) > 0
        AND COALESCE(je.reference_type, '') = 'recurring_rent'
      ORDER BY cr.credit_amount DESC
      LIMIT 1
    ) rent_credit ON true
    LEFT JOIN LATERAL (
      SELECT ec_inner.id, ec_inner.name, ec_inner.category_group
      FROM public.expense_categories ec_inner
      WHERE ec_inner.account_id = COALESCE(rent_credit.account_id, a.id)
        AND ec_inner.company_id = je.company_id
        AND ec_inner.deleted_at IS NULL
      ORDER BY ec_inner.is_archived ASC, ec_inner.is_system DESC, ec_inner.created_at ASC
      LIMIT 1
    ) ec ON true
    WHERE je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND COALESCE(je.reference_type, '') NOT IN ('expense', 'expense_reversal', 'expense_reclassification', 'opening', 'closing', 'year_end_closing', 'fiscal_year_closing', 'fx_adjustment', 'recurring_rent_reversal')
      AND NOT EXISTS (
        SELECT 1 FROM public.journal_entries rev
        WHERE rev.reference_type = 'recurring_rent_reversal'
          AND rev.reference_id = je.id
          AND rev.status = 'posted'
          AND rev.deleted_at IS NULL
      )
      AND (a.type = 'expense' OR a.code = 'MZ-1211209')
      AND a.code NOT IN ('5100', 'MZ-5101', 'MZ-5102', 'MZ-5103', 'MZ-5105', 'MZ-5106', 'MZ-5107', 'MZ-5205')
      AND a.code NOT LIKE '51%'
      AND a.code NOT LIKE 'MZ-5%'
      AND a.code NOT LIKE '312%'
      AND a.code NOT LIKE 'MZ-312%'
      AND (jel.debit_amount - jel.credit_amount) > 0
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
      AND (p_date_from IS NULL OR je.entry_date >= p_date_from)
      AND (p_date_to IS NULL OR je.entry_date <= p_date_to)

    UNION ALL

    SELECT
      'pay_' || p.id::text AS id,
      COALESCE(ec.id, a.id) AS category_id,
      COALESCE(ec.name, a.name_ar, 'سند صرف') AS category_name,
      COALESCE(ec.category_group, 'operating') AS category_group,
      p.payment_number AS voucher_number,
      COALESCE(NULLIF(TRIM(p.notes), ''), a.name_ar, 'سند صرف') AS description,
      p.amount::numeric AS amount,
      UPPER(TRIM(COALESCE(p.currency_code, 'SAR'))) AS currency_code,
      COALESCE(p.exchange_rate, 1)::numeric AS exchange_rate,
      p.payment_date::text AS expense_date,
      'paid' AS status,
      COALESCE(p.payment_method, 'cash') AS payment_method,
      p.created_at,
      p.branch_id,
      true AS is_journal_sourced
    FROM public.payments p
    JOIN public.accounts a ON p.counterparty_account_id = a.id
    LEFT JOIN LATERAL (
      SELECT ec_inner.id, ec_inner.name, ec_inner.category_group
      FROM public.expense_categories ec_inner
      WHERE ec_inner.account_id = a.id
        AND ec_inner.company_id = p.company_id
        AND ec_inner.deleted_at IS NULL
      ORDER BY ec_inner.is_archived ASC, ec_inner.is_system DESC, ec_inner.created_at ASC
      LIMIT 1
    ) ec ON true
    WHERE p.company_id = p_company_id
      AND p.type = 'disbursement'
      AND p.status = 'posted'
      AND p.deleted_at IS NULL
      AND (a.type = 'expense' OR a.code = 'MZ-1211209')
      AND a.code NOT IN ('5100', 'MZ-5101', 'MZ-5102', 'MZ-5103', 'MZ-5105', 'MZ-5106', 'MZ-5107', 'MZ-5205')
      AND a.code NOT LIKE '51%'
      AND a.code NOT LIKE 'MZ-5%'
      AND a.code NOT LIKE '312%'
      AND a.code NOT LIKE 'MZ-312%'
      AND NOT EXISTS (
        SELECT 1 FROM public.journal_entries je
        WHERE je.reference_id = p.id AND je.status = 'posted' AND je.deleted_at IS NULL
      )
      AND (p_branch_id IS NULL OR p.branch_id = p_branch_id)
      AND (p_date_from IS NULL OR p.payment_date >= p_date_from)
      AND (p_date_to IS NULL OR p.payment_date <= p_date_to)
  )
  SELECT * FROM all_records
  ORDER BY all_records.expense_date DESC, all_records.created_at DESC;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_unified_expenses(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_unified_expenses(uuid, uuid, date, date) TO authenticated, service_role;

-- ============================================================================
-- Update get_unified_expense_stats: exclude owner_draw from operating expenses
-- and report ownerDrawings separately
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_unified_expense_stats(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_date_from date DEFAULT NULL::date,
  p_date_to date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  vc uuid;
  v_branch_id uuid;
  v_stats jsonb;
BEGIN
  vc := public.verify_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(vc, p_branch_id);

  WITH unified AS (
    SELECT * FROM public.get_unified_expenses(vc, v_branch_id, p_date_from, p_date_to)
    WHERE status <> 'void'
  ),
  converted AS (
    SELECT
      u.*,
      ROUND(public.fn_to_base_amount(u.currency_code, u.amount, u.exchange_rate), 2) AS base_amount
    FROM unified u
  )
  SELECT jsonb_build_object(
    'totalExpenses', COALESCE(SUM(CASE WHEN COALESCE(category_group, 'operating') <> 'owner_draw' THEN base_amount ELSE 0 END), 0),
    'paidExpenses', COALESCE(SUM(CASE WHEN COALESCE(category_group, 'operating') <> 'owner_draw' AND status IN ('paid', 'posted') THEN base_amount ELSE 0 END), 0),
    'pendingExpenses', COALESCE(SUM(CASE WHEN COALESCE(category_group, 'operating') <> 'owner_draw' AND status = 'draft' THEN base_amount ELSE 0 END), 0),
    'ownerDrawings', COALESCE(SUM(CASE WHEN category_group = 'owner_draw' THEN base_amount ELSE 0 END), 0),
    'categoriesCount', COUNT(DISTINCT CASE WHEN COALESCE(category_group, 'operating') <> 'owner_draw' THEN category_id END),
    'totalExpensesYER', COALESCE(SUM(CASE WHEN COALESCE(category_group, 'operating') <> 'owner_draw' AND currency_code = 'YER' THEN amount ELSE 0 END), 0),
    'totalExpensesSAR', COALESCE(SUM(CASE WHEN COALESCE(category_group, 'operating') <> 'owner_draw' AND currency_code = 'SAR' THEN amount ELSE 0 END), 0)
  ) INTO v_stats
  FROM converted;

  RETURN COALESCE(v_stats, jsonb_build_object(
    'totalExpenses', 0, 'paidExpenses', 0, 'pendingExpenses', 0, 'ownerDrawings', 0,
    'categoriesCount', 0, 'totalExpensesYER', 0, 'totalExpensesSAR', 0
  ));
END;
$function$;

REVOKE ALL ON FUNCTION public.get_unified_expense_stats(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_unified_expense_stats(uuid, uuid, date, date) TO authenticated, service_role;
