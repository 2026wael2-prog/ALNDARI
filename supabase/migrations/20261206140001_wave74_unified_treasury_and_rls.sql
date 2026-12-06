-- ============================================================================
-- Wave 74A: Unified Company Treasury RLS Policies & Cashbox/Exchange RPCs
--   1. Allow unified rows (branch_id IS NULL) to be visible across all branches
--      of the company via RLS SELECT policies on cashboxes & exchange_companies.
--   2. Update fn_get_default_cash_account to match unified (branch_id IS NULL)
--      and branch-owned cashboxes strictly by currency.
--   3. Allow create_cashbox & create_exchange_company to preserve p_branch_id = NULL
--      for unified company-wide cashboxes & exchange companies.
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

DROP POLICY IF EXISTS cashboxes_select ON public.cashboxes;
CREATE POLICY cashboxes_select ON public.cashboxes
  FOR SELECT TO authenticated
  USING (
    (SELECT is_super_admin())
    OR (
      company_id IN (SELECT get_auth_companies())
      AND (
        branch_id IS NULL
        OR company_id IN (SELECT fn_auth_all_branch_companies())
        OR branch_id IN (SELECT fn_auth_allowed_branches())
      )
    )
  );

DROP POLICY IF EXISTS exchange_companies_select ON public.exchange_companies;
CREATE POLICY exchange_companies_select ON public.exchange_companies
  FOR SELECT TO authenticated
  USING (
    (SELECT is_super_admin())
    OR (
      company_id IN (SELECT get_auth_companies())
      AND (
        branch_id IS NULL
        OR company_id IN (SELECT fn_auth_all_branch_companies())
        OR branch_id IN (SELECT fn_auth_allowed_branches())
      )
    )
  );

CREATE OR REPLACE FUNCTION public.fn_get_default_cash_account(
  p_company_id uuid,
  p_currency text DEFAULT 'SAR'::text,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_id uuid;
  v_curr text := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
BEGIN
  SELECT cb.account_id INTO v_id
  FROM public.cashboxes cb
  JOIN public.accounts a ON a.id = cb.account_id
  WHERE cb.company_id = p_company_id
    AND (cb.branch_id IS NULL OR (p_branch_id IS NOT NULL AND cb.branch_id = p_branch_id))
    AND COALESCE(cb.is_active, true) = true
    AND a.allow_posting = true
    AND a.is_active = true
    AND a.deleted_at IS NULL
  ORDER BY
    CASE WHEN UPPER(TRIM(COALESCE(NULLIF(cb.currency_code, ''), NULLIF(a.currency_code, ''), 'SAR'))) = v_curr THEN 0 ELSE 1 END,
    CASE WHEN p_branch_id IS NOT NULL AND cb.branch_id = p_branch_id THEN 0 ELSE 1 END,
    a.code ASC
  LIMIT 1;

  IF v_id IS NOT NULL THEN
    RETURN v_id;
  END IF;

  SELECT a.id INTO v_id
  FROM public.accounts a
  WHERE a.company_id = p_company_id
    AND a.code LIKE '101%'
    AND a.allow_posting = true
    AND a.is_active = true
    AND a.deleted_at IS NULL
    AND (
      p_branch_id IS NULL
      OR NOT EXISTS (
        SELECT 1 FROM public.cashboxes cb
        WHERE cb.account_id = a.id
          AND cb.branch_id IS NOT NULL
          AND cb.branch_id <> p_branch_id
      )
    )
  ORDER BY
    CASE WHEN UPPER(TRIM(COALESCE(NULLIF(a.currency_code, ''), 'SAR'))) = v_curr THEN 0 ELSE 1 END,
    a.code ASC
  LIMIT 1;

  RETURN v_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_get_default_cash_account(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_get_default_cash_account(uuid, text, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.create_cashbox(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_name text DEFAULT 'صندوق جديد'::text,
  p_currency_code text DEFAULT 'SAR'::text,
  p_opening_balance numeric DEFAULT 0
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_parent_account_id uuid;
  v_next_code         text;
  v_account_id        uuid;
  v_cashbox_id        uuid;
  v_candidate_code    int;
  v_existing          record;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT EXISTS (
    SELECT 1 FROM public.user_company_roles
    WHERE company_id = p_company_id
      AND user_id = auth.uid()
      AND role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  IF p_branch_id IS NOT NULL THEN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  END IF;

  SELECT c.id AS cashbox_id, c.account_id, a.code AS account_code
  INTO v_existing
  FROM public.cashboxes c
  LEFT JOIN public.accounts a ON a.id = c.account_id
  WHERE c.company_id = p_company_id
    AND (c.branch_id IS NOT DISTINCT FROM p_branch_id)
    AND trim(c.name) = trim(p_name)
    AND c.currency_code = p_currency_code
    AND c.is_active = true
  LIMIT 1;

  IF v_existing.cashbox_id IS NOT NULL THEN
    RETURN json_build_object(
      'cashbox_id', v_existing.cashbox_id,
      'account_id', v_existing.account_id,
      'account_code', COALESCE(v_existing.account_code, '101007')
    );
  END IF;

  SELECT id INTO v_parent_account_id
  FROM public.accounts
  WHERE company_id = p_company_id
    AND code = '1010'
    AND deleted_at IS NULL
  LIMIT 1;

  IF v_parent_account_id IS NULL THEN
    INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, is_system, allow_posting)
    VALUES (p_company_id, '1010', 'صناديق النقدية', 'asset', 'SAR', true, false)
    RETURNING id INTO v_parent_account_id;
  END IF;

  SELECT COALESCE(MAX(CASE WHEN code ~ '^101[0-9]{3,}$' THEN code::int ELSE NULL END), 101000) + 1
  INTO v_candidate_code
  FROM public.accounts
  WHERE company_id = p_company_id;

  WHILE EXISTS (
    SELECT 1 FROM public.accounts
    WHERE company_id = p_company_id
      AND code = v_candidate_code::text
  ) LOOP
    v_candidate_code := v_candidate_code + 1;
  END LOOP;

  v_next_code := v_candidate_code::text;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, parent_id, is_system, allow_posting)
  VALUES (p_company_id, v_next_code, p_name, 'asset', p_currency_code, v_parent_account_id, false, true)
  RETURNING id INTO v_account_id;

  INSERT INTO public.cashboxes (company_id, branch_id, name, account_id, currency_code, opening_balance, created_by)
  VALUES (p_company_id, p_branch_id, p_name, v_account_id, p_currency_code, COALESCE(p_opening_balance, 0), auth.uid())
  RETURNING id INTO v_cashbox_id;

  RETURN json_build_object(
    'cashbox_id', v_cashbox_id,
    'account_id', v_account_id,
    'account_code', v_next_code
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_exchange_company(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_name text DEFAULT 'شركة صرافة جديدة'::text,
  p_currency_code text DEFAULT 'SAR'::text,
  p_opening_balance numeric DEFAULT 0
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_parent_account_id uuid;
  v_next_code         text;
  v_account_id        uuid;
  v_entity_id         uuid;
  v_candidate_code    int;
  v_existing          record;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT EXISTS (
    SELECT 1 FROM public.user_company_roles
    WHERE company_id = p_company_id
      AND user_id = auth.uid()
      AND role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  IF p_branch_id IS NOT NULL THEN
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  END IF;

  SELECT e.id AS exchange_company_id, e.account_id, a.code AS account_code
  INTO v_existing
  FROM public.exchange_companies e
  LEFT JOIN public.accounts a ON a.id = e.account_id
  WHERE e.company_id = p_company_id
    AND (e.branch_id IS NOT DISTINCT FROM p_branch_id)
    AND trim(e.name) = trim(p_name)
    AND e.currency_code = p_currency_code
    AND e.is_active = true
  LIMIT 1;

  IF v_existing.exchange_company_id IS NOT NULL THEN
    RETURN json_build_object(
      'exchange_company_id', v_existing.exchange_company_id,
      'account_id', v_existing.account_id,
      'account_code', COALESCE(v_existing.account_code, '103009')
    );
  END IF;

  SELECT id INTO v_parent_account_id
  FROM public.accounts
  WHERE company_id = p_company_id
    AND code = '1030'
    AND deleted_at IS NULL
  LIMIT 1;

  IF v_parent_account_id IS NULL THEN
    INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, is_system, allow_posting)
    VALUES (p_company_id, '1030', 'شركات الصرافة', 'asset', 'SAR', true, false)
    RETURNING id INTO v_parent_account_id;
  END IF;

  SELECT COALESCE(MAX(CASE WHEN code ~ '^103[0-9]{3,}$' THEN code::int ELSE NULL END), 103000) + 1
  INTO v_candidate_code
  FROM public.accounts
  WHERE company_id = p_company_id;

  WHILE EXISTS (
    SELECT 1 FROM public.accounts
    WHERE company_id = p_company_id
      AND code = v_candidate_code::text
  ) LOOP
    v_candidate_code := v_candidate_code + 1;
  END LOOP;

  v_next_code := v_candidate_code::text;

  INSERT INTO public.accounts (company_id, code, name_ar, type, currency_code, parent_id, is_system, allow_posting)
  VALUES (p_company_id, v_next_code, p_name, 'asset', p_currency_code, v_parent_account_id, false, true)
  RETURNING id INTO v_account_id;

  INSERT INTO public.exchange_companies (company_id, branch_id, name, account_id, currency_code, opening_balance, created_by)
  VALUES (p_company_id, p_branch_id, p_name, v_account_id, p_currency_code, COALESCE(p_opening_balance, 0), auth.uid())
  RETURNING id INTO v_entity_id;

  RETURN json_build_object(
    'exchange_company_id', v_entity_id,
    'account_id', v_account_id,
    'account_code', v_next_code
  );
END;
$function$;

COMMIT;
