-- =============================================================================
-- Wave 62: Fix Bin Aqeel Rent Categories & Reclassify Expense Voucher #2 Ledger
-- 1. Consolidates P&L rent accrual categories onto landlord payable accounts:
--    - '08cb6a73-b688-448c-8cb7-90069e1c2210' -> '2831ee47-8452-4abc-90b0-40390172ed91' (MZ-1211209)
--    - '81983129-25b8-422d-9483-e35c8011f4c2' -> '6571e69f-b011-4303-8d16-efc58f84e5ae' (MZ-121556)
--    Renames '2831ee47-8452-4abc-90b0-40390172ed91' to 'إيجار محل ومستودع بن عقيل'
--    and archives duplicate P&L-only accrual categories.
-- 2. Reclassifies 2026-12-01 expense voucher #2 (200,000 YER / 465.20 SAR)
--    from P&L expense account 3211020003 to Bin Aqeel ledger MZ-1211209 so
--    Bin Aqeel opening balance (300,000 YER له) is reduced to 100,000 YER له.
-- 3. Updates get_unified_expenses so recurring_rent lines resolve category_id
--    to the landlord counterparty account/category and exclude expense_reclassification.
-- =============================================================================

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_branch_id uuid := 'd8771318-20f8-4260-9ac6-e40c3378a5e1';
  v_user_id uuid := 'ed408868-2de1-451c-9dbd-abbe734c253c';
  v_aqeel_acc_id uuid := '2ad630cd-2c15-5901-9dc9-402a13a94e0c';
  v_aqeel_party_id uuid := '1f5c32af-5eab-4a39-9b07-fdb516d8137f';
  v_pl_rent_acc_id uuid := 'd661e0b2-fcd6-4aea-bb43-3f68eabfd127';
  v_exp_id uuid := 'b4166b72-09fe-4891-b8bc-b19d7aa00a2c';
  v_je_id uuid;
BEGIN
  PERFORM set_config('app.rpc_authorized', 'true', true);

  -- 1) Consolidate expense records & categories onto landlord rent accounts
  UPDATE public.expenses
  SET category_id = '2831ee47-8452-4abc-90b0-40390172ed91',
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND category_id = '08cb6a73-b688-448c-8cb7-90069e1c2210';

  UPDATE public.expenses
  SET category_id = '6571e69f-b011-4303-8d16-efc58f84e5ae',
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND category_id = '81983129-25b8-422d-9483-e35c8011f4c2';

  UPDATE public.expense_categories
  SET name = 'إيجار محل ومستودع بن عقيل',
      updated_at = NOW()
  WHERE id = '2831ee47-8452-4abc-90b0-40390172ed91'
    AND company_id = v_company_id
    AND deleted_at IS NULL;

  UPDATE public.expense_categories
  SET deleted_at = NOW(),
      updated_at = NOW()
  WHERE company_id = v_company_id
    AND id IN (
      '08cb6a73-b688-448c-8cb7-90069e1c2210',
      '81983129-25b8-422d-9483-e35c8011f4c2'
    )
    AND deleted_at IS NULL;

  -- 2) Reclassify 2026-12-01 payment (200,000 YER) from P&L 3211020003 to MZ-1211209
  IF EXISTS (
    SELECT 1 FROM public.expenses
    WHERE id = v_exp_id
      AND company_id = v_company_id
      AND deleted_at IS NULL
  ) AND NOT EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND reference_type = 'expense_reclassification'
      AND reference_id = v_exp_id
      AND deleted_at IS NULL
  ) THEN
    INSERT INTO public.journal_entries (
      company_id,
      branch_id,
      entry_date,
      description,
      reference_type,
      reference_id,
      status,
      created_by
    ) VALUES (
      v_company_id,
      v_branch_id,
      '2026-12-01',
      'تصحيح توجيه دفعة إيجار بن عقيل (سند مصروف #2 — 200,000 ر.ي) من مصروف الإيجارات إلى حساب بن عقيل',
      'expense_reclassification',
      v_exp_id,
      'draft',
      v_user_id
    )
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id,
      company_id,
      branch_id,
      account_id,
      party_id,
      debit_amount,
      credit_amount,
      currency_code,
      exchange_rate,
      foreign_amount,
      description
    ) VALUES
    (
      v_je_id,
      v_company_id,
      v_branch_id,
      v_aqeel_acc_id,
      v_aqeel_party_id,
      465.2,
      0,
      'YER',
      0.002326,
      200000,
      'دفعة إيجار بن عقيل — نقداً مع محمد مقابل 50 ر.ع حوالة من البسيري'
    ),
    (
      v_je_id,
      v_company_id,
      v_branch_id,
      v_pl_rent_acc_id,
      NULL,
      0,
      465.2,
      'YER',
      0.002326,
      200000,
      'تسوية الازدواج على حساب مصروف الإيجارات وتوجيه السداد لحساب بن عقيل'
    );

    UPDATE public.journal_entries
    SET status = 'posted'
    WHERE id = v_je_id;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.get_unified_expenses(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL,
  p_date_from date DEFAULT NULL,
  p_date_to date DEFAULT NULL
)
RETURNS TABLE (
  id text,
  category_id uuid,
  category_name text,
  voucher_number text,
  description text,
  amount numeric,
  currency_code text,
  exchange_rate numeric,
  expense_date text,
  status text,
  payment_method text,
  created_at timestamptz,
  branch_id uuid,
  is_journal_sourced boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $func$
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  RETURN QUERY
  WITH all_records AS (
    -- 1) سجلات جدول expenses المباشرة
    SELECT
      e.id::text AS id,
      e.category_id,
      COALESCE(ec.name, 'غير مصنف') AS category_name,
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
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND (p_date_from IS NULL OR e.expense_date >= p_date_from)
      AND (p_date_to IS NULL OR e.expense_date <= p_date_to)

    UNION ALL

    -- 2) قيود اليومية التشغيلية (الإيجارات ومصاريف المحل واليومية) مع استبعاد الأرصدة الافتتاحية والإقفال وتكلفة المبيعات
    SELECT
      'jel_' || jel.id::text AS id,
      COALESCE(ec.id, rent_credit.account_id, a.id) AS category_id,
      COALESCE(ec.name, rent_credit.account_name, a.name_ar, 'مصروف تشغيلي') AS category_name,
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
      SELECT ec_inner.id, ec_inner.name
      FROM public.expense_categories ec_inner
      WHERE ec_inner.account_id = COALESCE(rent_credit.account_id, a.id)
        AND ec_inner.company_id = je.company_id
        AND ec_inner.deleted_at IS NULL
      ORDER BY ec_inner.is_system DESC, ec_inner.created_at ASC
      LIMIT 1
    ) ec ON true
    WHERE je.company_id = p_company_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND COALESCE(je.reference_type, '') NOT IN ('expense', 'expense_reclassification', 'opening', 'closing', 'year_end_closing', 'fx_adjustment', 'recurring_rent_reversal')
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

    -- 3) سندات الصرف في payments التي لا ترتبط بقيود يومية مدرجة
    SELECT
      'pay_' || p.id::text AS id,
      COALESCE(ec.id, a.id) AS category_id,
      COALESCE(ec.name, a.name_ar, 'سند صرف') AS category_name,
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
      SELECT ec_inner.id, ec_inner.name
      FROM public.expense_categories ec_inner
      WHERE ec_inner.account_id = a.id
        AND ec_inner.company_id = p.company_id
        AND ec_inner.deleted_at IS NULL
      ORDER BY ec_inner.is_system DESC, ec_inner.created_at ASC
      LIMIT 1
    ) ec ON true
    WHERE p.company_id = p_company_id
      AND p.type = 'disbursement'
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
$func$;

REVOKE EXECUTE ON FUNCTION public.get_unified_expenses(uuid, uuid, date, date) FROM anon, PUBLIC;
GRANT  EXECUTE ON FUNCTION public.get_unified_expenses(uuid, uuid, date, date) TO authenticated, service_role;
