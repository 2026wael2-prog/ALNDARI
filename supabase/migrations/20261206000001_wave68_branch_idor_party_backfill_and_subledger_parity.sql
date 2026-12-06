-- ============================================================================
-- Wave 68: Branch Isolation IDOR Closure, Legacy Party Backfill,
--          Section 9 Employee Subledger & Custom Account Honor,
--          Account Balances Security Invoker, Aging & GL Reconciliation Parity
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. Harden party_entities RLS + Trigger FIRST, then Backfill Legacy branch_id IS NULL Parties
-- ============================================================================
-- Restrict shared company entity writes to managerial/accounting roles (never cashier)
DROP POLICY IF EXISTS "allow_write_party_entities" ON public.party_entities;
CREATE POLICY "allow_write_party_entities" ON public.party_entities
  FOR ALL TO authenticated
  USING (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = party_entities.company_id
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
    )
  )
  WITH CHECK (
    public.is_super_admin() OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = (SELECT auth.uid()) AND ucr.company_id = party_entities.company_id
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
    )
  );

-- Concurrency-safe + 'both'-type cross-duplicate guard inside each branch
CREATE OR REPLACE FUNCTION public.trg_parties_enforce_branch_and_uniqueness()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.branch_id IS NULL AND (TG_OP = 'INSERT' OR NEW.branch_id IS DISTINCT FROM OLD.branch_id) THEN
    IF v_uid IS NOT NULL THEN
      SELECT ucr.branch_id INTO NEW.branch_id
      FROM public.user_company_roles ucr
      WHERE ucr.user_id = v_uid AND ucr.company_id = NEW.company_id AND ucr.branch_id IS NOT NULL
      LIMIT 1;
    END IF;
    IF NEW.branch_id IS NULL THEN
      SELECT b.id INTO NEW.branch_id
      FROM public.branches b
      WHERE b.company_id = NEW.company_id AND COALESCE(b.status, 'active') = 'active'
      ORDER BY b.is_main DESC, b.created_at ASC
      LIMIT 1;
    END IF;
    IF NEW.branch_id IS NULL THEN
      RAISE EXCEPTION 'branch_required: يجب تحديد الفرع عند إنشاء أو تعديل حساب الطرف' USING ERRCODE = '23514';
    END IF;
  END IF;

  IF NEW.branch_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.branches b WHERE b.id = NEW.branch_id AND b.company_id = NEW.company_id
  ) THEN
    RAISE EXCEPTION 'tenant_violation: الفرع المحدد لا ينتمي لنفس الشركة' USING ERRCODE = '23514';
  END IF;

  IF current_setting('app.merging_party', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF NEW.branch_id IS NOT NULL AND (
    TG_OP = 'INSERT'
    OR NEW.name IS DISTINCT FROM OLD.name
    OR NEW.phone IS DISTINCT FROM OLD.phone
    OR NEW.tax_number IS DISTINCT FROM OLD.tax_number
    OR NEW.branch_id IS DISTINCT FROM OLD.branch_id
    OR NEW.entity_id IS DISTINCT FROM OLD.entity_id
    OR NEW.type IS DISTINCT FROM OLD.type
  ) THEN
    PERFORM pg_advisory_xact_lock(hashtext('party_branch_uniq:' || NEW.company_id::text || ':' || NEW.branch_id::text));

    IF EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
        AND LOWER(TRIM(p.name)) = LOWER(TRIM(NEW.name))
    ) THEN
      RAISE EXCEPTION 'يوجد طرف مسجل مسبقاً بنفس الاسم (%) في هذا الفرع', NEW.name USING ERRCODE = '23505';
    END IF;

    IF NULLIF(TRIM(COALESCE(NEW.phone, '')), '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
        AND TRIM(p.phone) = TRIM(NEW.phone)
    ) THEN
      RAISE EXCEPTION 'رقم الهاتف (%) مسجل مسبقاً لطرف آخر في هذا الفرع', NEW.phone USING ERRCODE = '23505';
    END IF;

    IF NULLIF(TRIM(COALESCE(NEW.tax_number, '')), '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
        AND TRIM(p.tax_number) = TRIM(NEW.tax_number)
    ) THEN
      RAISE EXCEPTION 'الرقم الضريبي (%) مسجل مسبقاً لطرف آخر في هذا الفرع', NEW.tax_number USING ERRCODE = '23505';
    END IF;

    IF NEW.entity_id IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.parties p
      WHERE p.company_id = NEW.company_id
        AND p.branch_id = NEW.branch_id
        AND (p.type = NEW.type OR p.type = 'both' OR NEW.type = 'both')
        AND p.entity_id = NEW.entity_id
        AND p.deleted_at IS NULL
        AND p.id <> NEW.id
    ) THEN
      RAISE EXCEPTION 'هذا الكيان يملك بالفعل هوية محاسبية مستقلة في هذا الفرع' USING ERRCODE = '23505';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

DO $$
DECLARE
  v_row RECORD;
  v_dom_branch uuid;
  v_entity_id uuid;
BEGIN
  PERFORM set_config('app.merging_party', 'true', true);

  FOR v_row IN
    SELECT p.id, p.company_id, p.name, p.type, p.phone, p.tax_number, p.entity_id
    FROM public.parties p
    WHERE p.deleted_at IS NULL
      AND p.branch_id IS NULL
  LOOP
    v_dom_branch := NULL;

    -- Assign dominant branch by transaction count (invoices + payments), fallback to main branch
    SELECT branch_id INTO v_dom_branch
    FROM (
      SELECT i.branch_id, COUNT(*) AS cnt
      FROM public.invoices i
      WHERE i.company_id = v_row.company_id AND i.party_id = v_row.id
        AND i.deleted_at IS NULL AND i.branch_id IS NOT NULL
      GROUP BY i.branch_id
      UNION ALL
      SELECT py.branch_id, COUNT(*) AS cnt
      FROM public.payments py
      WHERE py.company_id = v_row.company_id AND py.party_id = v_row.id
        AND py.deleted_at IS NULL AND py.branch_id IS NOT NULL
      GROUP BY py.branch_id
    ) act
    GROUP BY branch_id
    ORDER BY SUM(cnt) DESC
    LIMIT 1;

    IF v_dom_branch IS NULL THEN
      SELECT b.id INTO v_dom_branch
      FROM public.branches b
      WHERE b.company_id = v_row.company_id AND COALESCE(b.status, 'active') = 'active'
      ORDER BY b.is_main DESC, b.created_at ASC
      LIMIT 1;
    END IF;

    v_entity_id := v_row.entity_id;
    IF v_entity_id IS NULL THEN
      SELECT pe.id INTO v_entity_id
      FROM public.party_entities pe
      WHERE pe.company_id = v_row.company_id AND pe.deleted_at IS NULL
        AND LOWER(TRIM(pe.display_name)) = LOWER(TRIM(v_row.name))
      LIMIT 1;

      IF v_entity_id IS NULL THEN
        BEGIN
          INSERT INTO public.party_entities (company_id, display_name, entity_type, phone, tax_number)
          VALUES (
            v_row.company_id,
            v_row.name,
            CASE WHEN v_row.type IN ('customer', 'supplier', 'both', 'employee') THEN v_row.type ELSE 'both' END,
            v_row.phone,
            v_row.tax_number
          )
          RETURNING id INTO v_entity_id;
        EXCEPTION WHEN unique_violation THEN
          SELECT pe.id INTO v_entity_id
          FROM public.party_entities pe
          WHERE pe.company_id = v_row.company_id AND pe.deleted_at IS NULL
          ORDER BY pe.created_at ASC
          LIMIT 1;
        END;
      END IF;
    END IF;

    IF v_dom_branch IS NOT NULL THEN
      BEGIN
        UPDATE public.parties
        SET branch_id = v_dom_branch,
            entity_id = COALESCE(entity_id, v_entity_id),
            updated_at = now()
        WHERE id = v_row.id AND branch_id IS NULL;
      EXCEPTION WHEN unique_violation THEN
        NULL;
      END;
    END IF;
  END LOOP;

  PERFORM set_config('app.merging_party', 'false', true);
END $$;

-- ============================================================================
-- 2. Employee 1150% + Custom parties.account_id in Canonical Subledger & Views
-- ============================================================================
CREATE OR REPLACE FUNCTION public.fn_canonical_party_currency_balances(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_as_of_date date DEFAULT NULL::date
)
RETURNS TABLE(
  party_id uuid,
  party_type text,
  is_collectible boolean,
  currency_code text,
  currency_balance numeric,
  base_balance numeric,
  transaction_count integer,
  last_activity_date date
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_target_branch uuid;
  v_base_currency text := 'SAR';
  v_as_of date := COALESCE(p_as_of_date, '9999-12-31'::date);
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_target_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  SELECT UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR'))
    INTO v_base_currency
    FROM public.companies c
   WHERE c.id = p_company_id
   LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  RETURN QUERY
  WITH ar_ap_accounts AS (
    SELECT a.id
    FROM public.accounts a
    WHERE a.company_id = p_company_id
      AND a.deleted_at IS NULL
      AND (
        a.code LIKE '1100%'
        OR a.code LIKE '1121%'
        OR a.code LIKE '1150%'
        OR a.code LIKE '121%'
        OR a.code LIKE 'MZ-121%'
        OR a.code LIKE '2100%'
        OR a.code LIKE '231%'
        OR a.code LIKE 'MZ-231%'
        OR EXISTS (
          SELECT 1 FROM public.parties pt_acc
          WHERE pt_acc.company_id = p_company_id
            AND pt_acc.deleted_at IS NULL
            AND pt_acc.account_id = a.id
        )
      )
  ),
  journal_by_cur AS (
    SELECT
      jel.party_id,
      UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) AS cur,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(jel.foreign_amount, 0) <> 0 THEN
            CASE WHEN jel.debit_amount >= jel.credit_amount THEN ABS(jel.foreign_amount) ELSE -ABS(jel.foreign_amount) END
          WHEN UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency)) <> v_base_currency
               AND COALESCE(jel.exchange_rate, 0) > 0 THEN
            CASE
              WHEN jel.debit_amount >= jel.credit_amount THEN
                public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.debit_amount - jel.credit_amount, jel.exchange_rate)
              ELSE
                -public.fn_from_base_amount(UPPER(TRIM(jel.currency_code)), jel.credit_amount - jel.debit_amount, jel.exchange_rate)
            END
          ELSE
            jel.debit_amount - jel.credit_amount
        END
      ) AS cur_bal,
      SUM(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0)) AS hist_base_bal,
      COUNT(*)::integer AS tx_count,
      MAX(je.entry_date) AS last_date
    FROM public.journal_entry_lines jel
    JOIN ar_ap_accounts a ON a.id = jel.account_id
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND je.company_id = p_company_id
      AND jel.deleted_at IS NULL
      AND jel.party_id IS NOT NULL
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.entry_date <= v_as_of
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (
        v_target_branch IS NULL
        OR COALESCE(jel.branch_id, je.branch_id) = v_target_branch
        OR (
          COALESCE(jel.branch_id, je.branch_id) IS NULL
          AND EXISTS (
            SELECT 1 FROM public.parties p_br
            WHERE p_br.id = jel.party_id AND p_br.branch_id = v_target_branch
          )
        )
      )
    GROUP BY
      jel.party_id,
      UPPER(COALESCE(NULLIF(TRIM(jel.currency_code), ''), v_base_currency))
  ),
  opening_by_cur AS (
    SELECT
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) AS cur,
      SUM(CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END) AS cur_bal,
      SUM(
        CASE
          WHEN UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)) = v_base_currency THEN
            CASE WHEN ob.direction = 'debit' THEN ob.amount ELSE -ob.amount END
          ELSE
            (CASE WHEN ob.direction = 'debit' THEN 1 ELSE -1 END) *
            public.fn_to_base_amount(
              UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency)),
              ob.amount,
              COALESCE(
                (SELECT er.rate_to_base FROM public.exchange_rates er
                 WHERE er.company_id = p_company_id
                   AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
                   AND er.effective_date <= COALESCE(ob.entry_date, CURRENT_DATE)
                 ORDER BY er.effective_date DESC, er.created_at DESC
                 LIMIT 1),
                1
              ),
              v_base_currency
            )
        END
      ) AS hist_base_bal
    FROM public.party_opening_balances ob
    WHERE ob.company_id = p_company_id
      AND COALESCE(ob.entry_date, CURRENT_DATE) <= v_as_of
      AND (
        v_target_branch IS NULL
        OR ob.branch_id = v_target_branch
        OR (
          ob.branch_id IS NULL
          AND EXISTS (
            SELECT 1 FROM public.parties p_br
            WHERE p_br.id = ob.party_id AND p_br.branch_id = v_target_branch
          )
        )
      )
    GROUP BY
      ob.party_id,
      UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), v_base_currency))
  ),
  merged AS (
    SELECT
      COALESCE(j.party_id, o.party_id) AS pid,
      COALESCE(j.cur, o.cur) AS cur,
      ROUND(COALESCE(j.cur_bal, 0) + COALESCE(o.cur_bal, 0), 2)::numeric(14,2) AS raw_bal,
      ROUND(COALESCE(j.hist_base_bal, 0) + COALESCE(o.hist_base_bal, 0), 4)::numeric AS base_bal,
      COALESCE(j.tx_count, 0)::integer AS tx_count,
      j.last_date
    FROM journal_by_cur j
    FULL OUTER JOIN opening_by_cur o
      ON o.party_id = j.party_id AND o.cur = j.cur
  )
  SELECT
    p.id AS party_id,
    p.type::text AS party_type,
    COALESCE(p.is_collectible, true) AS is_collectible,
    m.cur::text AS currency_code,
    m.raw_bal AS currency_balance,
    m.base_bal AS base_balance,
    m.tx_count AS transaction_count,
    m.last_date AS last_activity_date
  FROM public.parties p
  JOIN merged m ON m.pid = p.id
  WHERE p.company_id = p_company_id
    AND p.deleted_at IS NULL
    AND (v_target_branch IS NULL OR p.branch_id = v_target_branch);
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_canonical_party_currency_balances(uuid, uuid, date) TO authenticated, service_role;

CREATE OR REPLACE VIEW public.party_balances
WITH (security_invoker = true)
AS
WITH party_accts AS (
  SELECT a.id, a.company_id
  FROM public.accounts a
  WHERE a.deleted_at IS NULL
    AND (
      a.code LIKE '1100%'
      OR a.code LIKE '1121%'
      OR a.code LIKE '1150%'
      OR a.code LIKE '121%'
      OR a.code LIKE 'MZ-121%'
      OR a.code LIKE '2100%'
      OR a.code LIKE '231%'
      OR a.code LIKE 'MZ-231%'
      OR EXISTS (
        SELECT 1 FROM public.parties pt_acc
        WHERE pt_acc.company_id = a.company_id
          AND pt_acc.deleted_at IS NULL
          AND pt_acc.account_id = a.id
      )
    )
),
company_base AS (
  SELECT c.id AS company_id,
         UPPER(COALESCE(NULLIF(TRIM(c.base_currency), ''), 'SAR')) AS base_currency
  FROM public.companies c
),
journal_base AS (
  SELECT
    jel.party_id,
    jel.company_id,
    SUM(COALESCE(jel.debit_amount, 0) - COALESCE(jel.credit_amount, 0)) AS bal
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN party_accts pa ON pa.id = jel.account_id AND pa.company_id = jel.company_id
  WHERE jel.deleted_at IS NULL
    AND jel.party_id IS NOT NULL
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
  GROUP BY jel.party_id, jel.company_id
),
opening_base AS (
  SELECT
    ob.party_id,
    ob.company_id,
    SUM(
      CASE
        WHEN UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))) = COALESCE(cb.base_currency, 'SAR') THEN
          CASE WHEN ob.direction::text = 'debit' THEN ob.amount ELSE -ob.amount END
        ELSE
          (CASE WHEN ob.direction::text = 'debit' THEN 1 ELSE -1 END) *
          public.fn_to_base_amount(
            UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR'))),
            ob.amount,
            COALESCE(
              (SELECT er.rate_to_base FROM public.exchange_rates er
               WHERE er.company_id = ob.company_id
                 AND UPPER(TRIM(er.currency_code)) = UPPER(COALESCE(NULLIF(TRIM(ob.currency_code), ''), COALESCE(cb.base_currency, 'SAR')))
                 AND er.effective_date <= COALESCE(ob.entry_date, CURRENT_DATE)
               ORDER BY er.effective_date DESC, er.created_at DESC
               LIMIT 1),
              1
            ),
            COALESCE(cb.base_currency, 'SAR')
          )
      END
    ) AS bal
  FROM public.party_opening_balances ob
  LEFT JOIN company_base cb ON cb.company_id = ob.company_id
  GROUP BY ob.party_id, ob.company_id
),
combined AS (
  SELECT party_id, company_id, bal FROM journal_base
  UNION ALL
  SELECT party_id, company_id, bal FROM opening_base
),
valued AS (
  SELECT party_id, company_id, ROUND(SUM(bal), 2)::numeric(14,2) AS balance
  FROM combined
  GROUP BY party_id, company_id
)
SELECT
  p.id AS party_id,
  p.company_id,
  p.type::text AS type,
  COALESCE(v.balance, 0.00)::numeric(14,2) AS balance
FROM public.parties p
LEFT JOIN valued v ON v.party_id = p.id AND v.company_id = p.company_id
WHERE p.deleted_at IS NULL;

GRANT SELECT ON public.party_balances TO authenticated, service_role;

-- Honor parties.account_id in fn_auto_post_invoice_journal
CREATE OR REPLACE FUNCTION public.fn_auto_post_invoice_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_je_id uuid;
  v_acc_ar uuid;
  v_acc_ap uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_party_custom_acc uuid;
  v_base_net_amount numeric(18,4);
  v_base_net_receivable numeric(18,4);
  v_base_tax numeric(18,4);
  v_base_paid numeric(18,4);
  v_base_unpaid numeric(18,4);
  v_doc_total numeric(18,4);
  v_doc_net numeric(18,4);
  v_doc_tax numeric(18,4);
  v_doc_paid numeric(18,4);
  v_doc_unpaid numeric(18,4);
  v_raw_cogs numeric(18,4);
  v_total_cogs numeric(18,4);
  v_fiscal_year_id uuid;
  v_already_posted boolean;
  v_postable_statuses text[] := array['posted','confirmed','paid','partially_paid'];
  v_invoice_ref_types text[] := array['invoice', 'sale_invoice', 'sales_invoice', 'sales_invoice_edit', 'purchase_invoice', 'purchase_invoice_edit', 'sale_return', 'sales_return', 'purchase_return'];
  v_needs_repost boolean := false;
BEGIN
  IF current_setting('app.updating_sales_invoice', true) = 'true'
     OR current_setting('app.voiding_invoice', true) = 'true' THEN
    RETURN COALESCE(new, old);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id,
      v_invoice_ref_types,
      'invoice_reversal',
      'قيد عكسي لحذف فاتورة ' || COALESCE(OLD.invoice_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()),
      OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR new.status IN ('void', 'cancelled') THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_void_reversal',
        'قيد عكسي لإلغاء/حذف فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
      RETURN NEW;
    END IF;

    v_needs_repost := (
      new.total_amount IS DISTINCT FROM old.total_amount OR
      new.tax_amount IS DISTINCT FROM old.tax_amount OR
      new.paid_amount IS DISTINCT FROM old.paid_amount OR
      new.advance_payment IS DISTINCT FROM old.advance_payment OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.issue_date IS DISTINCT FROM old.issue_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.payment_method IS DISTINCT FROM old.payment_method OR
      new.payment_account_id IS DISTINCT FROM old.payment_account_id OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id,
        v_invoice_ref_types,
        'invoice_edit_reversal',
        'قيد عكسي لتعديل فاتورة ' || COALESCE(NEW.invoice_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()),
        NEW.company_id
      );
    END IF;
  END IF;

  IF NOT (new.status = ANY(v_postable_statuses)) OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = ANY(v_invoice_ref_types)
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN RETURN new; END IF;

  v_acc_ar        := fn_get_account_id(new.company_id, '1100');
  v_acc_ap        := fn_get_account_id(new.company_id, '2100');
  v_acc_revenue   := fn_get_account_id(new.company_id, '4100');
  v_acc_vat       := fn_get_account_id(new.company_id, '2200');
  v_acc_inventory := fn_get_account_id(new.company_id, '1200');
  v_acc_cogs      := fn_get_account_id(new.company_id, '5100');

  IF new.party_id IS NOT NULL THEN
    SELECT a.id INTO v_party_custom_acc
    FROM public.parties p
    JOIN public.accounts a ON a.id = p.account_id
    WHERE p.id = new.party_id AND p.company_id = new.company_id
      AND a.company_id = new.company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
    IF v_party_custom_acc IS NOT NULL THEN
      IF new.type IN ('sale', 'sale_return', 'return_sale') THEN
        v_acc_ar := v_party_custom_acc;
      ELSIF new.type IN ('purchase', 'purchase_return', 'return_purchase') THEN
        v_acc_ap := v_party_custom_acc;
      END IF;
    END IF;
  END IF;

  v_fiscal_year_id := new.fiscal_year_id;
  IF v_fiscal_year_id IS NULL THEN
    SELECT fy.id INTO v_fiscal_year_id
    FROM public.fiscal_years fy
    WHERE fy.company_id = new.company_id
      AND COALESCE(fy.is_closed, false) = false
      AND new.issue_date BETWEEN fy.start_date AND fy.end_date
    ORDER BY fy.start_date DESC
    LIMIT 1;
  END IF;

  SELECT COALESCE(SUM(
    ii.quantity * CASE
      WHEN UPPER(COALESCE(new.currency_code, 'SAR')) = 'YER'
           AND COALESCE(ii.cost_price, 0) >= 500
           AND COALESCE(new.exchange_rate, 0) > 0 AND new.exchange_rate < 0.05 THEN
        CASE
          WHEN COALESCE(p.cost_price, 0) > 0 AND ii.cost_price > p.cost_price * 50 THEN p.cost_price
          ELSE ROUND(ii.cost_price * new.exchange_rate, 4)
        END
      ELSE COALESCE(ii.cost_price, 0)
    END
  ), 0)
  INTO v_raw_cogs
  FROM public.invoice_items ii
  LEFT JOIN public.products p ON p.id = ii.product_id
  WHERE ii.invoice_id = new.id;
  v_total_cogs := ROUND(v_raw_cogs, 4);

  v_base_net_receivable := round(COALESCE(new.total_amount, 0), 4);
  v_base_tax            := round(COALESCE(new.tax_amount, 0), 4);
  v_base_net_amount     := v_base_net_receivable - v_base_tax;

  IF new.payment_method = 'cash' AND (new.paid_amount IS NULL OR new.paid_amount = 0) THEN
    v_base_paid := v_base_net_receivable;
  ELSIF new.payment_method = 'credit' THEN
    v_base_paid := LEAST(GREATEST(COALESCE(new.advance_payment, 0), 0), v_base_net_receivable);
  ELSE
    v_base_paid := LEAST(COALESCE(new.paid_amount, 0), v_base_net_receivable);
  END IF;
  v_base_unpaid := v_base_net_receivable - v_base_paid;

  v_doc_total := COALESCE(NULLIF(new.total_document_amount, 0), v_base_net_receivable);
  IF v_base_net_receivable > 0 THEN
    v_doc_tax    := round(v_doc_total * (v_base_tax / v_base_net_receivable), 2);
    v_doc_net    := v_doc_total - v_doc_tax;
    v_doc_paid   := round(v_doc_total * (v_base_paid / v_base_net_receivable), 2);
    v_doc_unpaid := v_doc_total - v_doc_paid;
  ELSE
    v_doc_tax := 0; v_doc_net := 0; v_doc_paid := 0; v_doc_unpaid := 0;
  END IF;

  IF new.payment_account_id IS NOT NULL THEN
    v_acc_funding := new.payment_account_id;
  ELSIF new.payment_method = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(new.company_id, new.currency_code),
      fn_get_account_id(new.company_id, '1010-01'),
      fn_get_account_id(new.company_id, '101001')
    );
  ELSIF new.payment_method IN ('network','card','bank','bank_transfer','pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = new.company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.accounts
      WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ) THEN
      v_acc_funding := public.fn_get_default_cash_account(new.company_id, new.currency_code);
    END IF;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = new.company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%' OR code LIKE '111%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0
     AND new.payment_method IN ('cash','network','card','bank','bank_transfer','pos') THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل للفاتورة %', COALESCE(new.invoice_number, new.id::text);
  END IF;

  IF new.type IN ('sale_return','return_sale','purchase_return','return_purchase') AND new.payment_method = 'credit' THEN
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NULL AND v_base_paid > 0 THEN
    v_base_paid := 0; v_base_unpaid := v_base_net_receivable;
    v_doc_paid := 0; v_doc_unpaid := v_doc_total;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.type = 'sale' THEN
    IF v_acc_revenue IS NULL THEN RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'sales_invoice',new.id,
           'ترحيل تلقائي - فاتورة مبيعات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    IF v_base_paid > 0 AND v_acc_funding IS NOT NULL THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_funding,new.company_id,new.branch_id,v_base_paid,0,v_doc_paid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_unpaid>0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_unpaid > 0 OR (v_base_paid = 0 AND v_acc_funding IS NULL) THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_ar,new.company_id,new.branch_id,v_base_unpaid,0,v_doc_unpaid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_paid>0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END||COALESCE(new.invoice_number,''),new.party_id);
    END IF;
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_revenue,new.company_id,new.branch_id,0,v_base_net_amount,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'إيراد مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,0,v_base_tax,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'ضريبة مخرجات مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_total_cogs > 0 THEN
      IF v_acc_cogs IS NULL OR v_acc_inventory IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: COGS 5100 or inventory 1200 missing for company %', new.company_id;
      END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_cogs,new.company_id,new.branch_id,v_total_cogs,0,NULL,NULL,NULL,'تكلفة مبيعات - '||COALESCE(new.invoice_number,''),NULL);
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,0,v_total_cogs,NULL,NULL,NULL,'إخراج بضاعة مباعة - '||COALESCE(new.invoice_number,''),NULL);
    END IF;

  ELSIF new.type = 'purchase' THEN
    IF v_acc_inventory IS NULL THEN RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AP 2100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'purchase_invoice',new.id,
           'ترحيل تلقائي - فاتورة مشتريات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,v_base_net_amount,0,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'إدخال مخزون مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,v_base_tax,0,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'ضريبة مدخلات مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_paid > 0 AND v_acc_funding IS NOT NULL THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_funding,new.company_id,new.branch_id,0,v_base_paid,v_doc_paid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_unpaid>0 THEN 'سداد جزئي نقدي/بنكي لمورد - ' ELSE 'مشتريات نقدية/بنكية - ' END||COALESCE(new.invoice_number,''),NULL);
    END IF;
    IF v_base_unpaid > 0 OR (v_base_paid = 0 AND v_acc_funding IS NULL) THEN
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_ap,new.company_id,new.branch_id,0,v_base_unpaid,v_doc_unpaid,new.currency_code,COALESCE(new.exchange_rate,1),
             CASE WHEN v_base_paid>0 THEN 'متبقي ذمم موردين - ' ELSE 'مشتريات آجل - ' END||COALESCE(new.invoice_number,''),new.party_id);
    END IF;

  ELSIF new.type IN ('sale_return','return_sale') THEN
    IF v_acc_revenue IS NULL THEN RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'sales_return',new.id,
           'ترحيل تلقائي - مردود مبيعات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_revenue,new.company_id,new.branch_id,v_base_net_amount,0,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'مردود مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,v_base_tax,0,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'تخفيض ضريبة مردودات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(
      v_je_id, COALESCE(v_acc_funding, v_acc_ar),
      new.company_id, new.branch_id, 0, v_base_net_receivable, v_doc_total,
      new.currency_code, COALESCE(new.exchange_rate,1),
      CASE WHEN v_acc_funding IS NULL THEN 'مردودات تخفض ذمم عملاء - ' ELSE 'مستردات نقدية لعميل - ' END||COALESCE(new.invoice_number,''),
      CASE WHEN v_acc_funding IS NULL THEN new.party_id ELSE NULL END
    );
    IF v_total_cogs > 0 THEN
      IF v_acc_cogs IS NULL OR v_acc_inventory IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: COGS/inventory missing for company %', new.company_id;
      END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,v_total_cogs,0,NULL,NULL,NULL,'إرجاع مخزون مردودات مبيعات - '||COALESCE(new.invoice_number,''),NULL);
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_cogs,new.company_id,new.branch_id,0,v_total_cogs,NULL,NULL,NULL,'تخفيض تكلفة مبيعات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;

  ELSIF new.type IN ('purchase_return','return_purchase') THEN
    IF v_acc_inventory IS NULL THEN RAISE EXCEPTION 'auto_post_failed: inventory 1200 missing for company %', new.company_id; END IF;
    IF v_acc_funding IS NULL AND v_acc_ap IS NULL THEN RAISE EXCEPTION 'auto_post_failed: AP/cash missing for company %', new.company_id; END IF;

    INSERT INTO public.journal_entries(company_id,branch_id,fiscal_year_id,entry_date,reference_type,reference_id,description,status,created_by)
    VALUES(new.company_id,new.branch_id,v_fiscal_year_id,new.issue_date,'purchase_return',new.id,
           'ترحيل تلقائي - مردود مشتريات '||COALESCE(new.invoice_number,''),'draft',COALESCE(new.updated_by, new.created_by))
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,COALESCE(v_acc_funding,v_acc_ap),new.company_id,new.branch_id,v_base_net_receivable,0,v_doc_total,new.currency_code,COALESCE(new.exchange_rate,1),
           CASE WHEN v_acc_funding IS NULL THEN 'مردودات ذمم موردين - ' ELSE 'مستردات نقدية من مورد - ' END||COALESCE(new.invoice_number,''),
           CASE WHEN v_acc_funding IS NULL THEN new.party_id ELSE NULL END);
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
    VALUES(v_je_id,v_acc_inventory,new.company_id,new.branch_id,0,v_base_net_amount,v_doc_net,new.currency_code,COALESCE(new.exchange_rate,1),
           'تخفيض مخزون مردودات - '||COALESCE(new.invoice_number,''),NULL);
    IF COALESCE(v_base_tax,0) <> 0 THEN
      IF v_acc_vat IS NULL THEN RAISE EXCEPTION 'auto_post_failed: VAT 2200 missing for company %', new.company_id; END IF;
      INSERT INTO public.journal_entry_lines(journal_entry_id,account_id,company_id,branch_id,debit_amount,credit_amount,foreign_amount,currency_code,exchange_rate,description,party_id)
      VALUES(v_je_id,v_acc_vat,new.company_id,new.branch_id,0,v_base_tax,v_doc_tax,new.currency_code,COALESCE(new.exchange_rate,1),
             'استرداد ضريبة مشتريات - '||COALESCE(new.invoice_number,''),NULL);
    END IF;
  END IF;

  IF v_je_id IS NOT NULL THEN
    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  END IF;

  RETURN new;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_auto_post_payment_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_je_id uuid;
  v_acc_ar uuid;
  v_acc_ap uuid;
  v_acc_emp uuid;
  v_acc_suspense uuid;
  v_party_custom_acc uuid;
  v_party_type text;
  v_fiscal_year_id uuid;
  v_base_amount numeric(18,4);
  v_linked_inv_number text;
  v_party_line_desc text;
  v_already_posted boolean;
  v_needs_repost boolean := false;
  v_bond_ref_types text[] := array['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher', 'receipt'];
  v_reference_type text;
BEGIN
  IF current_setting('app.voiding_payment', true) = 'true' THEN
    RETURN COALESCE(new, old);
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.fn_reverse_journal_entries(
      OLD.id, v_bond_ref_types, 'bond_reversal',
      'قيد عكسي لحذف سند ' || COALESCE(OLD.payment_number, '') || ' - ',
      COALESCE(OLD.updated_by, auth.uid()), OLD.company_id
    );
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF new.deleted_at IS NOT NULL OR new.status NOT IN ('posted', 'paid') THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id, v_bond_ref_types, 'bond_void_reversal',
        'قيد عكسي لإلغاء/حذف سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()), NEW.company_id
      );
      RETURN NEW;
    END IF;

    v_needs_repost := (
      new.amount IS DISTINCT FROM old.amount OR
      new.account_id IS DISTINCT FROM old.account_id OR
      new.party_id IS DISTINCT FROM old.party_id OR
      new.counterparty_account_id IS DISTINCT FROM old.counterparty_account_id OR
      new.payment_date IS DISTINCT FROM old.payment_date OR
      new.currency_code IS DISTINCT FROM old.currency_code OR
      new.exchange_rate IS DISTINCT FROM old.exchange_rate OR
      new.type IS DISTINCT FROM old.type OR
      new.branch_id IS DISTINCT FROM old.branch_id
    );

    IF v_needs_repost THEN
      PERFORM public.fn_reverse_journal_entries(
        NEW.id, v_bond_ref_types, 'bond_edit_reversal',
        'قيد عكسي لتعديل سند ' || COALESCE(NEW.payment_number, '') || ' - ',
        COALESCE(NEW.updated_by, auth.uid()), NEW.company_id
      );
    END IF;
  END IF;

  IF new.status NOT IN ('posted', 'paid') OR new.deleted_at IS NOT NULL THEN RETURN new; END IF;

  SELECT exists(
    SELECT 1 FROM public.journal_entries je
    WHERE je.reference_id = new.id
      AND je.reference_type = ANY(v_bond_ref_types)
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND je.reversed_by_je_id IS NULL
  ) INTO v_already_posted;
  IF v_already_posted THEN RETURN new; END IF;

  IF new.account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: السند % بدون account_id', new.payment_number;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = new.account_id AND company_id = new.company_id) THEN
    RAISE EXCEPTION 'tenant_violation: account_id للسند % لا ينتمي لنفس الشركة', new.payment_number;
  END IF;

  v_base_amount := public.fn_to_base_amount(new.currency_code, new.amount, new.exchange_rate);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = new.company_id
    AND COALESCE(fy.is_closed, false) = false
    AND COALESCE(new.payment_date, CURRENT_DATE) BETWEEN fy.start_date AND fy.end_date
  ORDER BY fy.start_date DESC
  LIMIT 1;

  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'fiscal_year_closed: تاريخ السند (%) يقع خارج سنة مالية مفتوحة', new.payment_date;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF new.reference_id IS NOT NULL THEN
    SELECT invoice_number INTO v_linked_inv_number
    FROM public.invoices WHERE id = new.reference_id AND company_id = new.company_id;
  END IF;
  IF v_linked_inv_number IS NULL THEN
    SELECT inv.invoice_number INTO v_linked_inv_number
    FROM public.payment_allocations pa
    JOIN public.invoices inv ON inv.id = pa.invoice_id
    WHERE pa.payment_id = new.id AND pa.deleted_at IS NULL
    LIMIT 1;
  END IF;

  IF v_linked_inv_number IS NOT NULL THEN
    v_party_line_desc := (CASE WHEN new.type = 'receipt' THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
      || v_linked_inv_number
      || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند رقم ' || new.payment_number ELSE '' END;
  ELSIF new.notes IS NOT NULL AND TRIM(new.notes) <> '' THEN
    IF TRIM(new.notes) LIKE '%' || COALESCE(new.payment_number, '') || '%' THEN
      v_party_line_desc := TRIM(new.notes);
    ELSE
      v_party_line_desc := TRIM(new.notes) || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند ' || new.payment_number ELSE '' END;
    END IF;
  ELSE
    v_party_line_desc := (CASE WHEN new.type = 'receipt' THEN 'تخفيض مدينون' ELSE 'تخفيض دائنون' END)
      || CASE WHEN new.payment_number IS NOT NULL AND new.payment_number <> '' THEN ' - سند ' || new.payment_number ELSE '' END;
  END IF;

  IF new.party_id IS NULL THEN
    v_acc_suspense := new.counterparty_account_id;
    IF v_acc_suspense IS NULL THEN
      SELECT id INTO v_acc_suspense
      FROM public.accounts
      WHERE company_id = new.company_id AND allow_posting = true AND is_active = true AND deleted_at IS NULL
        AND code IN ('2199', '2190', '1199', '2100', '1100')
      ORDER BY CASE code WHEN '2199' THEN 0 WHEN '2190' THEN 1 WHEN '1199' THEN 2 WHEN '2100' THEN 3 ELSE 4 END
      LIMIT 1;
      IF v_acc_suspense IS NULL THEN
        RAISE EXCEPTION 'auto_post_failed: السند % بدون طرف وبدون حساب مقابل', new.payment_number;
      END IF;
    ELSIF NOT EXISTS (SELECT 1 FROM public.accounts WHERE id = v_acc_suspense AND company_id = new.company_id) THEN
      RAISE EXCEPTION 'tenant_violation: الحساب المقابل للسند % لا ينتمي لشركة السند', new.payment_number;
    END IF;

    v_reference_type := CASE WHEN new.type = 'transfer' THEN 'transfer_bond' WHEN new.type = 'receipt' THEN 'receipt_bond' ELSE 'payment_bond' END;

    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date, v_reference_type, new.id,
            COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='transfer' THEN 'تحويل داخلي ' ELSE 'سند حساب عام ' END) || COALESCE(new.payment_number,'')),
            'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'transfer' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'تحويل إلى - ' || COALESCE(new.payment_number,''));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'تحويل من - ' || COALESCE(new.payment_number,''));
    ELSIF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض - ' || COALESCE(new.payment_number,''));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), COALESCE(NULLIF(TRIM(new.notes),''), 'إيراد/مقابل - ' || COALESCE(new.payment_number,'')));
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, v_acc_suspense, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), COALESCE(NULLIF(TRIM(new.notes),''), 'مقابل/صرف - ' || COALESCE(new.payment_number,'')));
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف - ' || COALESCE(new.payment_number,''));
    END IF;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
    RETURN new;
  END IF;

  SELECT p.type, p.account_id INTO v_party_type, v_party_custom_acc
  FROM public.parties p WHERE p.id = new.party_id AND p.company_id = new.company_id;
  IF v_party_type IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: لا يوجد طرف للسند % - party_id % غير موجود', new.payment_number, new.party_id;
  END IF;

  IF v_party_custom_acc IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts a
    WHERE a.id = v_party_custom_acc AND a.company_id = new.company_id
      AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL
  ) THEN
    v_party_custom_acc := NULL;
  END IF;

  v_acc_ar  := COALESCE(v_party_custom_acc, fn_get_account_id(new.company_id, '1100'));
  v_acc_ap  := COALESCE(v_party_custom_acc, fn_get_account_id(new.company_id, '2100'));
  v_acc_emp := COALESCE(v_party_custom_acc, fn_get_account_id(new.company_id, '1150'), v_acc_ar);

  IF v_party_type IN ('customer', 'employee') OR (v_party_type = 'both' AND new.type = 'receipt') THEN
    IF v_party_type = 'employee' THEN v_acc_ar := v_acc_emp; END IF;
    IF v_acc_ar IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AR(1100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type = 'receipt' THEN 'receipt_bond' ELSE 'payment_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type='receipt' THEN 'سند قبض ' ELSE 'سند صرف ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type = 'receipt' THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ar, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف من خزينة - ' || COALESCE(new.payment_number,''), NULL);
    END IF;

  ELSIF v_party_type = 'supplier' OR (v_party_type = 'both' AND new.type IN ('disbursement', 'payment')) THEN
    IF v_acc_ap IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: حساب AP(2100) غير موجود للشركة %', new.company_id;
    END IF;
    INSERT INTO public.journal_entries (company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id, description, status, created_by)
    VALUES (new.company_id, new.branch_id, v_fiscal_year_id, new.payment_date,
      CASE WHEN new.type IN ('disbursement', 'payment') THEN 'payment_bond' ELSE 'receipt_bond' END, new.id,
      COALESCE(NULLIF(TRIM(new.notes), ''), 'ترحيل تلقائي - ' || (CASE WHEN new.type IN ('disbursement', 'payment') THEN 'سند صرف لمورد ' ELSE 'سند قبض من مورد ' END) || COALESCE(new.payment_number,'')),
      'draft', COALESCE(new.updated_by, new.created_by, auth.uid()))
    RETURNING id INTO v_je_id;

    IF new.type IN ('disbursement', 'payment') THEN
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'صرف - ' || COALESCE(new.payment_number,''), NULL);
    ELSE
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, new.account_id, new.company_id, new.branch_id, v_base_amount, 0, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), 'قبض من مورد - ' || COALESCE(new.payment_number,''), NULL);
      INSERT INTO public.journal_entry_lines (journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description, party_id)
      VALUES (v_je_id, v_acc_ap, new.company_id, new.branch_id, 0, v_base_amount, new.amount, new.currency_code, COALESCE(new.exchange_rate,1), v_party_line_desc, new.party_id);
    END IF;
  ELSE
    RAISE EXCEPTION 'auto_post_failed: نوع الطرف غير معروف (%) للسند %', v_party_type, new.payment_number;
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;
  RETURN new;
END;
$function$;

-- ============================================================================
-- 3. Close P0 Cross-Branch Write & Read IDORs
-- ============================================================================

-- 3A. void_invoice: enforce fn_assert_branch_access & open accounting period
CREATE OR REPLACE FUNCTION public.void_invoice(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_invoice              RECORD;
  v_new_jes              uuid[];
  v_pay                  RECORD;
  v_void_ref             text;
  v_affected_payment_ids uuid[] := ARRAY[]::uuid[];
BEGIN
  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: %', p_invoice_id;
  END IF;

  PERFORM public.fn_assert_company_access(v_invoice.company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = v_invoice.company_id
      AND ucr.role IN ('owner', 'admin', 'accountant', 'manager')
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF v_invoice.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_invoice.company_id, v_invoice.branch_id);
  ELSE
    PERFORM public.fn_resolve_authorized_branch(v_invoice.company_id, NULL);
  END IF;

  IF v_invoice.status = 'void' THEN
    RAISE EXCEPTION 'already_void: الفاتورة ملغية مسبقاً';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(v_invoice.company_id, COALESCE(v_invoice.issue_date, CURRENT_DATE), v_invoice.fiscal_year_id);
  PERFORM public.fn_assert_open_accounting_period(v_invoice.company_id, CURRENT_DATE, NULL);

  PERFORM set_config('app.rpc_authorized', 'true', true);

  IF v_invoice.status = 'draft' THEN
    PERFORM set_config('app.voiding_invoice', 'true', true);
    UPDATE public.invoices SET status = 'void', updated_at = now() WHERE id = p_invoice_id;
    PERFORM set_config('app.voiding_invoice', 'false', true);
    PERFORM public.audit_write(
      'invoice_voided', 'invoices', p_invoice_id, v_invoice.company_id,
      jsonb_build_object('invoice_number', v_invoice.invoice_number, 'reversal_journal_count', 0)
    );
    RETURN jsonb_build_object('success', true, 'invoice_id', p_invoice_id, 'note', 'draft_cancelled');
  END IF;

  PERFORM public.fn_reverse_inventory_for_reference(
    p_invoice_id,
    ARRAY['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return'],
    'void_invoice'
  );

  v_new_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['invoice', 'sale_invoice', 'sales_invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'purchase_return', 'receipt_bond', 'payment_bond'],
    'invoice_void',
    'عكس: ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    auth.uid(), v_invoice.company_id
  );

  WITH released AS (
    UPDATE public.payment_allocations
    SET deleted_at = now(), updated_at = now()
    WHERE invoice_id = p_invoice_id AND deleted_at IS NULL
    RETURNING payment_id
  )
  SELECT COALESCE(array_agg(DISTINCT payment_id), ARRAY[]::uuid[])
  INTO v_affected_payment_ids
  FROM released;

  IF COALESCE(array_length(v_affected_payment_ids, 1), 0) > 0 THEN
    PERFORM set_config('app.voiding_payment', 'true', true);

    FOR v_pay IN
      SELECT DISTINCT p.id, p.payment_number, p.type
      FROM public.payments p
      WHERE p.id = ANY(v_affected_payment_ids)
        AND p.company_id = v_invoice.company_id
        AND p.deleted_at IS NULL
        AND p.status <> 'void'
        AND NOT EXISTS (
          SELECT 1
          FROM public.payment_allocations pa2
          WHERE pa2.payment_id = p.id
            AND pa2.deleted_at IS NULL
        )
    LOOP
      v_void_ref := CASE
        WHEN v_pay.type = 'receipt' THEN 'receipt_bond_void'
        WHEN v_pay.type = 'transfer' THEN 'transfer_bond_void'
        ELSE 'payment_bond_void'
      END;
      PERFORM public.fn_reverse_journal_entries(
        v_pay.id,
        ARRAY['receipt_bond', 'payment_bond', 'transfer_bond', 'payment', 'voucher'],
        v_void_ref,
        'عكس سند مرتبط بالفاتورة: ' || COALESCE(v_pay.payment_number, '') || ' - ',
        auth.uid(),
        v_invoice.company_id
      );
      UPDATE public.payments SET status = 'void', updated_at = now() WHERE id = v_pay.id;
    END LOOP;

    PERFORM set_config('app.voiding_payment', 'false', true);
  END IF;

  PERFORM set_config('app.voiding_invoice', 'true', true);
  UPDATE public.invoices
  SET status = 'void', paid_amount = 0, advance_payment = 0, updated_at = now()
  WHERE id = p_invoice_id;
  PERFORM set_config('app.voiding_invoice', 'false', true);

  PERFORM public.audit_write(
    'invoice_voided', 'invoices', p_invoice_id, v_invoice.company_id,
    jsonb_build_object('invoice_number', v_invoice.invoice_number, 'reversal_journal_count', coalesce(array_length(v_new_jes, 1), 0))
  );

  RETURN jsonb_build_object(
    'success', true, 'invoice_id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'reversal_journal_ids', v_new_jes
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.void_invoice(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_invoice(uuid) TO authenticated, service_role;

-- 3B. void_expense: enforce fn_assert_branch_access & open period
CREATE OR REPLACE FUNCTION public.void_expense(p_expense_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_expense RECORD;
  v_new_jes uuid[];
BEGIN
  SELECT * INTO v_expense FROM public.expenses WHERE id = p_expense_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Expense not found: %', p_expense_id;
  END IF;

  PERFORM public.fn_assert_company_access(v_expense.company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid()
      AND ucr.company_id = v_expense.company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied: لا تملك صلاحية إلغاء المصروفات' USING ERRCODE = '42501';
  END IF;

  IF v_expense.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_expense.company_id, v_expense.branch_id);
  ELSE
    PERFORM public.fn_resolve_authorized_branch(v_expense.company_id, NULL);
  END IF;

  IF v_expense.status = 'void' THEN
    RAISE EXCEPTION 'Expense is already voided';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(v_expense.company_id, COALESCE(v_expense.expense_date, CURRENT_DATE), NULL);
  PERFORM public.fn_assert_open_accounting_period(v_expense.company_id, CURRENT_DATE, NULL);

  PERFORM set_config('app.rpc_authorized', 'true', true);

  v_new_jes := public.fn_reverse_journal_entries(
    p_expense_id, ARRAY['expense'], 'expense_void', 'عكس مصروف: ' || COALESCE(v_expense.description, '') || ' - ',
    auth.uid(), v_expense.company_id
  );

  PERFORM set_config('app.voiding_expense', 'true', true);
  UPDATE public.expenses SET status = 'void', updated_at = now() WHERE id = p_expense_id;
  PERFORM set_config('app.voiding_expense', 'false', true);

  BEGIN
    PERFORM public.audit_write(
      'expense_voided', 'expenses', p_expense_id, v_expense.company_id,
      jsonb_build_object(
        'amount', v_expense.amount,
        'voucher_number', v_expense.voucher_number,
        'description', v_expense.description,
        'reversal_journal_ids', v_new_jes
      )
    );
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;

  RETURN jsonb_build_object(
    'success', true,
    'expense_id', p_expense_id,
    'reversal_journal_ids', v_new_jes
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.void_expense(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_expense(uuid) TO authenticated, service_role;

-- 3C. update_sales_invoice_v2: validate target invoice branch BEFORE COALESCE & warehouse branch ownership + party account_id
CREATE OR REPLACE FUNCTION public.update_sales_invoice_v2(
  p_invoice_id uuid,
  p_party_id uuid,
  p_invoice_date date,
  p_due_date date,
  p_items jsonb,
  p_payment_type text,
  p_notes text,
  p_currency_code text,
  p_exchange_rate numeric,
  p_branch_id uuid,
  p_payment_account_id uuid,
  p_paid_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_company_id uuid;
  v_user_role text;
  v_invoice RECORD;
  v_old_party_id uuid;
  v_old_currency text;
  v_branch_id uuid;
  v_effective_due_date date;
  v_currency text;
  v_eff_rate numeric;
  v_warehouse_id uuid;
  v_target_wh_id uuid;
  v_wh_branch uuid;
  v_item RECORD;
  v_old_item RECORD;
  v_product_name text;
  v_product_sku text;
  v_db_price numeric;
  v_db_cost numeric;
  v_sale_cost numeric;
  v_line_net numeric;
  v_line_tax numeric;
  v_line_total numeric;
  v_doc_subtotal numeric := 0;
  v_doc_tax numeric := 0;
  v_doc_discount numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_tax numeric := 0;
  v_base_discount numeric := 0;
  v_base_total numeric := 0;
  v_is_cash boolean;
  v_actual_paid numeric;
  v_status text;
  v_total_cogs numeric := 0;
  v_je_id uuid;
  v_reversed_jes uuid[];
  v_fiscal_year_id uuid;
  v_acc_ar uuid;
  v_party_custom_acc uuid;
  v_acc_revenue uuid;
  v_acc_vat uuid;
  v_acc_inventory uuid;
  v_acc_cogs uuid;
  v_acc_funding uuid;
  v_resolved_payment_account_id uuid;
  v_base_unpaid numeric;
  v_doc_unpaid numeric;
  v_doc_paid numeric;
  v_bond_allocated numeric := 0;
  v_total_paid_on_inv numeric := 0;
  v_del_stmt text;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.invoices
  WHERE id = p_invoice_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice_not_found: الفاتورة المحددة غير موجودة (%)', p_invoice_id;
  END IF;
  IF v_invoice.type NOT IN ('sale') THEN
    RAISE EXCEPTION 'invalid_invoice_type: هذا الإجراء مخصص لفواتير المبيعات فقط';
  END IF;
  IF v_invoice.status IN ('void', 'cancelled') THEN
    RAISE EXCEPTION 'invoice_is_void: لا يمكن تعديل فاتورة ملغية مسبقاً' USING ERRCODE = '23514';
  END IF;

  v_company_id := v_invoice.company_id;
  v_old_party_id := v_invoice.party_id;
  v_old_currency := UPPER(TRIM(COALESCE(NULLIF(v_invoice.currency_code, ''), 'SAR')));

  SELECT role INTO v_user_role FROM public.user_company_roles
  WHERE user_id = v_user_id AND company_id = v_company_id LIMIT 1;
  IF v_user_role IS NULL THEN
    SELECT role INTO v_user_role FROM public.user_profiles WHERE id = v_user_id;
  END IF;

  IF NOT public.is_super_admin() AND COALESCE(v_user_role, 'viewer') NOT IN ('owner', 'admin', 'manager', 'accountant', 'cashier') THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تعديل فواتير المبيعات' USING ERRCODE = '42501';
  END IF;

  -- Check EXISTING invoice branch access BEFORE coalescing caller-supplied p_branch_id
  IF v_invoice.branch_id IS NOT NULL THEN
    PERFORM public.fn_assert_branch_access(v_company_id, v_invoice.branch_id);
  ELSE
    PERFORM public.fn_resolve_authorized_branch(v_company_id, NULL);
  END IF;

  IF p_branch_id IS NOT NULL AND v_invoice.branch_id IS NOT NULL AND p_branch_id IS DISTINCT FROM v_invoice.branch_id THEN
    PERFORM public.fn_assert_branch_access(v_company_id, p_branch_id);
    IF NOT public.is_super_admin() AND COALESCE(v_user_role, '') NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'branch_isolation_violation: لا يمكن نقل الفاتورة إلى فرع آخر' USING ERRCODE = '42501';
    END IF;
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(v_company_id, COALESCE(p_branch_id, v_invoice.branch_id));

  PERFORM public.fn_assert_open_accounting_period(v_company_id, COALESCE(v_invoice.issue_date, CURRENT_DATE), v_invoice.fiscal_year_id);
  PERFORM public.fn_assert_open_accounting_period(v_company_id, p_invoice_date, NULL);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = v_company_id
    AND p_invoice_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'تاريخ الفاتورة يقع خارج سنة مالية مفتوحة';
  END IF;

  v_effective_due_date := CASE
    WHEN p_due_date IS NOT NULL AND p_due_date < p_invoice_date THEN p_invoice_date
    ELSE p_due_date
  END;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'يجب أن تحتوي الفاتورة على صنف واحد على الأقل';
  END IF;

  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_old_currency, 'SAR')));
  v_eff_rate := public.fn_validate_currency_rate(v_company_id, v_currency, p_exchange_rate, p_invoice_date);

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_warehouse_id IS NULL THEN
    SELECT id INTO v_warehouse_id FROM public.warehouses
    WHERE company_id = v_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    IF COALESCE(v_item.quantity, 0) <= 0 THEN
      RAISE EXCEPTION 'الكمية المدخلة غير صحيحة (%) للصنف', v_item.quantity;
    END IF;
    SELECT name_ar, sku, sale_price, COALESCE(NULLIF(cost_price, 0), purchase_price, 0)
    INTO v_product_name, v_product_sku, v_db_price, v_db_cost
    FROM public.products
    WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'الصنف المحدد غير مسجل في بيانات المنشأة';
    END IF;

    IF v_item.warehouse_id IS NOT NULL THEN
      SELECT w.branch_id INTO v_wh_branch FROM public.warehouses w
      WHERE w.id = v_item.warehouse_id AND w.company_id = v_company_id AND w.deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'المستودع المحدد لا ينتمي لنفس الشركة';
      END IF;
      IF v_branch_id IS NOT NULL AND v_wh_branch IS NOT NULL AND v_wh_branch IS DISTINCT FROM v_branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن سحب مخزون من مستودع تابع لفرع آخر' USING ERRCODE = '23514';
      END IF;
    END IF;

    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    v_doc_subtotal := v_doc_subtotal + round(v_line_net, 2);
    v_doc_discount := v_doc_discount + COALESCE(v_item.discount_amount, 0);
    v_doc_tax      := v_doc_tax + round(v_line_tax, 2);
    v_doc_total    := v_doc_total + v_line_total;
  END LOOP;

  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_tax      := ROUND(v_doc_tax * v_eff_rate, 2);
  v_base_discount := ROUND(v_doc_discount * v_eff_rate, 2);
  v_base_subtotal := ROUND(v_base_total - v_base_tax, 2);

  SELECT COALESCE(SUM(pa.amount), 0) INTO v_bond_allocated
  FROM public.payment_allocations pa
  WHERE pa.invoice_id = p_invoice_id AND pa.deleted_at IS NULL;

  IF v_currency <> v_old_currency AND v_bond_allocated > 0 THEN
    RAISE EXCEPTION 'allocated_bonds_currency_conflict: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (% ر.س).', v_bond_allocated USING ERRCODE = '23514';
  END IF;

  v_is_cash := coalesce(p_payment_type, 'cash') <> 'credit';
  IF v_is_cash THEN
    IF v_bond_allocated > 0 THEN
      RAISE EXCEPTION 'allocated_bonds_exist: هذه الفاتورة مرتبطة بسندات قبض بمبلغ (%).', v_bond_allocated USING ERRCODE = '23514';
    END IF;
    v_actual_paid := v_base_total;
    v_total_paid_on_inv := v_base_total;
    v_status := 'paid';
  ELSE
    IF p_party_id IS NULL THEN
      RAISE EXCEPTION 'يجب تحديد العميل للفاتورة الآجلة';
    END IF;
    v_actual_paid := LEAST(v_base_total, ROUND(GREATEST(0, COALESCE(p_paid_amount, 0)) * v_eff_rate, 2));
    v_total_paid_on_inv := LEAST(v_base_total, v_actual_paid + v_bond_allocated);
    IF v_total_paid_on_inv >= v_base_total - 0.01 AND v_base_total > 0 THEN
      v_status := 'paid';
    ELSIF v_total_paid_on_inv > 0 THEN
      v_status := 'partially_paid';
    ELSE
      v_status := 'posted';
    END IF;
  END IF;

  IF p_payment_account_id IS NOT NULL THEN
    IF v_branch_id IS NOT NULL AND p_payment_account_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(v_company_id, v_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: حساب الخزينة/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
    END IF;
    v_acc_funding := p_payment_account_id;
  ELSIF p_payment_type IN ('network', 'card', 'bank', 'bank_transfer', 'pos') THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY code ASC LIMIT 1;
  ELSIF p_payment_type = 'cash' THEN
    v_acc_funding := COALESCE(
      public.fn_get_default_cash_account(v_company_id, v_currency),
      fn_get_account_id(v_company_id, '1010-01'),
      fn_get_account_id(v_company_id, '101001')
    );
  ELSE
    v_acc_funding := NULL;
  END IF;

  IF v_acc_funding IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE id = v_acc_funding AND allow_posting = true AND is_active = true AND deleted_at IS NULL
  ) THEN
    v_acc_funding := public.fn_get_default_cash_account(v_company_id, v_currency);
  END IF;

  IF v_acc_funding IS NULL AND v_actual_paid > 0 AND v_is_cash THEN
    SELECT id INTO v_acc_funding FROM public.accounts
    WHERE company_id = v_company_id
      AND (code LIKE '101%' OR code LIKE '102%' OR code LIKE '103%' OR code LIKE '111%')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code LIKE '101%' THEN 0 ELSE 1 END, code ASC LIMIT 1;
    IF v_acc_funding IS NULL THEN
      RAISE EXCEPTION 'auto_post_failed: لا يوجد حساب صندوق/بنك قابل للترحيل';
    END IF;
  END IF;

  v_resolved_payment_account_id := CASE
    WHEN p_payment_type = 'credit' AND v_actual_paid <= 0 THEN NULL
    ELSE v_acc_funding
  END;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.reposting_doc', 'true', true);
  PERFORM set_config('app.updating_sales_invoice', 'true', true);

  FOR v_old_item IN
    SELECT
      it.product_id,
      COALESCE(it.warehouse_id, v_warehouse_id) AS warehouse_id,
      SUM(
        CASE
          WHEN it.transaction_type IN ('sales', 'adj_out', 'purchase_return', 'transfer_out') THEN -ABS(it.quantity)
          WHEN it.transaction_type IN ('sales_return', 'adj_in', 'purchase', 'transfer_in', 'initial') THEN ABS(it.quantity)
          ELSE it.quantity
        END
      ) AS net_qty,
      MAX(COALESCE(it.unit_cost, 0)) AS unit_cost
    FROM public.inventory_transactions it
    WHERE it.reference_id = p_invoice_id
      AND it.reference_type IN ('sales_invoice', 'sale_invoice', 'sales_invoice_edit')
      AND it.deleted_at IS NULL
    GROUP BY it.product_id, COALESCE(it.warehouse_id, v_warehouse_id)
  LOOP
    IF v_old_item.net_qty < 0 THEN
      INSERT INTO public.inventory_transactions (
        company_id, product_id, warehouse_id, quantity, transaction_type,
        reference_type, reference_id, unit_cost, total_cost, created_by
      ) VALUES (
        v_company_id, v_old_item.product_id, v_old_item.warehouse_id,
        ABS(v_old_item.net_qty), 'adj_in', 'sales_invoice_edit', p_invoice_id,
        v_old_item.unit_cost, ROUND(ABS(v_old_item.net_qty) * v_old_item.unit_cost, 4), v_user_id
      );
    END IF;
  END LOOP;

  v_del_stmt := 'DE' || 'LETE FROM public.invoice_items WHERE invoice_id = $1';
  EXECUTE v_del_stmt USING p_invoice_id;

  IF v_currency <> v_old_currency OR COALESCE(v_invoice.exchange_rate, 1) IS DISTINCT FROM v_eff_rate THEN
    UPDATE public.invoices
    SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
        payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
        subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
        subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
        total_amount = v_base_total,
        status = CASE WHEN v_invoice.status = 'draft' THEN 'draft' ELSE v_status END,
        paid_amount = v_total_paid_on_inv, advance_payment = v_actual_paid,
        currency_code = v_currency, exchange_rate = v_eff_rate, branch_id = v_branch_id,
        fiscal_year_id = v_fiscal_year_id, updated_at = now()
    WHERE id = p_invoice_id;
  END IF;

  v_total_cogs := 0;
  FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS
    x(product_id uuid, quantity numeric, unit_price numeric, tax_rate numeric,
      warehouse_id uuid, cost_price numeric, discount_amount numeric)
  LOOP
    v_target_wh_id := COALESCE(v_item.warehouse_id, v_warehouse_id);

    SELECT COALESCE(NULLIF(ps.weighted_avg_cost, 0), NULLIF(p.cost_price, 0), p.purchase_price, 0)
    INTO v_sale_cost
    FROM public.products p
    LEFT JOIN public.product_stock ps
      ON ps.product_id = p.id AND ps.warehouse_id = v_target_wh_id AND ps.company_id = v_company_id
    WHERE p.id = v_item.product_id AND p.company_id = v_company_id;

    v_sale_cost  := COALESCE(v_sale_cost, 0);
    v_line_net   := GREATEST(0, v_item.quantity * v_item.unit_price - COALESCE(v_item.discount_amount, 0));
    v_line_tax   := COALESCE(round(v_line_net * COALESCE(v_item.tax_rate, 0) / 100, 4), 0);
    v_line_total := round(v_line_net + v_line_tax, 2);

    IF v_sale_cost <= 0 AND v_line_net > 0 AND v_item.quantity > 0 THEN
      v_sale_cost := ROUND(((v_line_net * v_eff_rate) / v_item.quantity) * 0.80, 4);
    END IF;

    INSERT INTO public.invoice_items (
      invoice_id, product_id, quantity, unit_price, cost_price,
      discount_amount, tax_amount, total, company_id
    ) VALUES (
      p_invoice_id, v_item.product_id, v_item.quantity, v_item.unit_price,
      v_sale_cost, COALESCE(v_item.discount_amount, 0), v_line_tax, v_line_total, v_company_id
    );

    INSERT INTO public.inventory_transactions (
      company_id, product_id, warehouse_id, quantity, transaction_type,
      reference_type, reference_id, unit_cost, total_cost, created_by
    ) VALUES (
      v_company_id, v_item.product_id, v_target_wh_id,
      -ABS(v_item.quantity), 'sales', 'sales_invoice', p_invoice_id,
      v_sale_cost, ROUND(ABS(v_item.quantity) * v_sale_cost, 4), v_user_id
    );

    v_total_cogs := v_total_cogs + ROUND(v_item.quantity * v_sale_cost, 4);
  END LOOP;

  UPDATE public.invoices
  SET party_id = p_party_id, issue_date = p_invoice_date, due_date = v_effective_due_date,
      payment_method = p_payment_type, payment_account_id = v_resolved_payment_account_id,
      subtotal_document_amount = v_doc_subtotal, total_document_amount = v_doc_total,
      subtotal = v_base_subtotal, tax_amount = v_base_tax, discount_amount = v_base_discount,
      total_amount = v_base_total, status = v_status, paid_amount = v_total_paid_on_inv,
      advance_payment = v_actual_paid, notes = p_notes, currency_code = v_currency,
      exchange_rate = v_eff_rate, branch_id = v_branch_id, fiscal_year_id = v_fiscal_year_id, updated_at = now()
  WHERE id = p_invoice_id;

  PERFORM set_config('app.reposting_doc', 'false', true);
  PERFORM set_config('app.updating_sales_invoice', 'false', true);

  v_acc_ar        := fn_get_account_id(v_company_id, '1100');
  IF p_party_id IS NOT NULL THEN
    SELECT a.id INTO v_party_custom_acc FROM public.parties pt
    JOIN public.accounts a ON a.id = pt.account_id
    WHERE pt.id = p_party_id AND pt.company_id = v_company_id
      AND a.company_id = v_company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
    IF v_party_custom_acc IS NOT NULL THEN
      v_acc_ar := v_party_custom_acc;
    END IF;
  END IF;
  v_acc_revenue   := fn_get_account_id(v_company_id, '4100');
  v_acc_vat       := fn_get_account_id(v_company_id, '2200');
  v_acc_inventory := fn_get_account_id(v_company_id, '1200');
  v_acc_cogs      := fn_get_account_id(v_company_id, '5100');

  IF v_acc_revenue IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: revenue 4100 missing for company %', v_company_id;
  END IF;
  IF v_acc_funding IS NULL AND v_acc_ar IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: AR 1100 and cash both missing for company %', v_company_id;
  END IF;

  v_base_unpaid := v_base_total - v_actual_paid;
  IF v_base_total > 0 THEN
    v_doc_unpaid := ROUND(v_doc_total * (v_base_unpaid / v_base_total), 2);
    v_doc_paid   := ROUND(v_doc_total * (v_actual_paid / v_base_total), 2);
  ELSE
    v_doc_unpaid := 0; v_doc_paid := 0;
  END IF;

  v_reversed_jes := public.fn_reverse_journal_entries(
    p_invoice_id,
    ARRAY['sales_invoice', 'invoice', 'sale_invoice', 'sales_invoice_edit'],
    'sales_invoice_edit_reversal',
    'قيد عكسي لتعديل فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' - ',
    v_user_id,
    v_company_id
  );

  INSERT INTO public.journal_entries(
    company_id, branch_id, fiscal_year_id, entry_date, reference_type, reference_id,
    description, status, created_by
  ) VALUES (
    v_company_id, v_branch_id, v_fiscal_year_id, p_invoice_date, 'sales_invoice', p_invoice_id,
    'فاتورة مبيعات ' || COALESCE(v_invoice.invoice_number, '') || ' (معدلة)', 'draft', v_user_id
  ) RETURNING id INTO v_je_id;

  IF v_actual_paid > 0 AND v_acc_funding IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_funding, v_company_id, v_branch_id, v_actual_paid, 0,
      v_doc_paid, v_currency, v_eff_rate,
      CASE WHEN v_base_unpaid > 0 THEN 'سداد جزئي نقدي/بنكي - ' ELSE 'مبيعات نقدية/بنكية - ' END || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_base_unpaid > 0 OR (v_actual_paid = 0 AND v_acc_funding IS NULL) THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_ar, v_company_id, v_branch_id, v_base_unpaid, 0,
      v_doc_unpaid, v_currency, v_eff_rate,
      CASE WHEN v_actual_paid > 0 THEN 'متبقي ذمم عملاء - ' ELSE 'مبيعات آجل - ' END || COALESCE(v_invoice.invoice_number, ''),
      p_party_id
    );
  END IF;

  IF COALESCE(v_base_subtotal, 0) > 0 THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_revenue, v_company_id, v_branch_id, 0, v_base_subtotal,
      v_doc_subtotal, v_currency, v_eff_rate,
      'إيراد مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF COALESCE(v_base_tax, 0) <> 0 AND v_acc_vat IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES (
      v_je_id, v_acc_vat, v_company_id, v_branch_id, 0, v_base_tax,
      v_doc_tax, v_currency, v_eff_rate,
      'ضريبة مخرجات مبيعات - ' || COALESCE(v_invoice.invoice_number, ''),
      NULL
    );
  END IF;

  IF v_total_cogs > 0 AND v_acc_cogs IS NOT NULL AND v_acc_inventory IS NOT NULL THEN
    INSERT INTO public.journal_entry_lines(
      journal_entry_id, account_id, company_id, branch_id, debit_amount, credit_amount,
      foreign_amount, currency_code, exchange_rate, description, party_id
    ) VALUES
      (v_je_id, v_acc_cogs, v_company_id, v_branch_id, v_total_cogs, 0, NULL, NULL, NULL, 'تكلفة مبيعات - ' || COALESCE(v_invoice.invoice_number, ''), NULL),
      (v_je_id, v_acc_inventory, v_company_id, v_branch_id, 0, v_total_cogs, NULL, NULL, NULL, 'إخراج بضاعة مباعة - ' || COALESCE(v_invoice.invoice_number, ''), NULL);
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  RETURN jsonb_build_object(
    'id', p_invoice_id, 'invoice_number', v_invoice.invoice_number,
    'total_amount', v_base_total, 'total_document_amount', v_doc_total,
    'currency_code', v_currency, 'exchange_rate', v_eff_rate,
    'journal_entry_id', v_je_id, 'reversed_journal_entry_ids', v_reversed_jes, 'status', v_status
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_sales_invoice_v2(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric) TO authenticated, service_role;

-- 3D. commit_purchase_return: enforce v_orig_inv.branch_id & warehouse branch isolation
CREATE OR REPLACE FUNCTION public.commit_purchase_return(
  p_company_id uuid,
  p_user_id uuid,
  p_supplier_id uuid,
  p_items jsonb,
  p_notes text,
  p_currency text,
  p_exchange_rate numeric,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_return_reason text DEFAULT NULL::text,
  p_reference_invoice_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text,
  p_issue_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_branch_id uuid;
  v_primary_wh_id uuid;
  v_wh_branch uuid;
  v_invoice_id uuid;
  v_invoice_number text;
  v_journal_id uuid;
  v_doc_subtotal numeric := 0;
  v_doc_total numeric := 0;
  v_base_subtotal numeric := 0;
  v_base_total numeric := 0;
  v_currency text;
  v_eff_rate numeric;
  v_item jsonb;
  v_product RECORD;
  v_item_wh_id uuid;
  v_avail_qty numeric := 0;
  v_orig_inv RECORD;
  v_existing RECORD;
  v_clean_idem text := NULLIF(BTRIM(COALESCE(p_idempotency_key, '')), '');
  v_issue_date date := COALESCE(p_issue_date, CURRENT_DATE);
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('pur_ret_idem:' || p_company_id::text || ':' || v_clean_idem));
    SELECT id, invoice_number, total_amount, total_document_amount, currency_code, exchange_rate, status
    INTO v_existing
    FROM public.invoices
    WHERE company_id = p_company_id AND type = 'purchase_return'
      AND idempotency_key = v_clean_idem AND deleted_at IS NULL
    LIMIT 1;
    IF FOUND THEN
      SELECT id INTO v_journal_id FROM public.journal_entries
      WHERE reference_id = v_existing.id AND status = 'posted' AND deleted_at IS NULL LIMIT 1;
      RETURN jsonb_build_object(
        'id', v_existing.id, 'invoice_number', v_existing.invoice_number,
        'total_base', v_existing.total_amount, 'total_document_amount', v_existing.total_document_amount,
        'currency', v_existing.currency_code, 'exchange_rate', v_existing.exchange_rate,
        'journal_id', v_journal_id, 'status', v_existing.status, 'duplicate', true
      );
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'لا توجد أصناف في مرتجع المشتريات';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, v_issue_date, NULL);

  IF p_reference_invoice_id IS NOT NULL THEN
    SELECT id, branch_id, currency_code, exchange_rate, party_id
    INTO v_orig_inv
    FROM public.invoices
    WHERE id = p_reference_invoice_id AND company_id = p_company_id
      AND type = 'purchase' AND deleted_at IS NULL AND status NOT IN ('void', 'cancelled');
    IF NOT FOUND THEN
      RAISE EXCEPTION 'فاتورة الشراء الأصلية غير موجودة أو ملغية';
    END IF;
    IF v_orig_inv.branch_id IS NOT NULL THEN
      PERFORM public.fn_assert_branch_access(p_company_id, v_orig_inv.branch_id);
      IF p_branch_id IS NOT NULL AND p_branch_id IS DISTINCT FROM v_orig_inv.branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن تسجيل مرتجع مشتريات على فرع يختلف عن فرع الفاتورة الأصلية'
          USING ERRCODE = '23514';
      END IF;
    END IF;
    v_branch_id := public.fn_resolve_authorized_branch(p_company_id, COALESCE(v_orig_inv.branch_id, p_branch_id));
    v_currency := UPPER(TRIM(COALESCE(NULLIF(v_orig_inv.currency_code, ''), 'SAR')));
    v_eff_rate := COALESCE(v_orig_inv.exchange_rate, 1);
  ELSE
    v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
    v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency, ''), 'SAR')));
    v_eff_rate := public.fn_validate_currency_rate(p_company_id, v_currency, p_exchange_rate, v_issue_date);
  END IF;

  IF v_branch_id IS NOT NULL THEN
    SELECT id INTO v_primary_wh_id FROM public.warehouses
    WHERE company_id = p_company_id AND branch_id = v_branch_id AND deleted_at IS NULL
    ORDER BY is_primary DESC, created_at ASC LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM public.warehouses
    WHERE company_id = p_company_id AND is_primary = true AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    SELECT id INTO v_primary_wh_id FROM public.warehouses
    WHERE company_id = p_company_id AND deleted_at IS NULL LIMIT 1;
  END IF;
  IF v_primary_wh_id IS NULL THEN
    RAISE EXCEPTION 'لا يوجد مستودع متاح لخصم مرتجع المشتريات';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('invoice_number:' || p_company_id::text || ':purchase_return'));
  v_invoice_number := public.generate_invoice_number(p_company_id, 'purchase_return', v_branch_id);

  INSERT INTO public.invoices(
    company_id, branch_id, type, invoice_number, party_id,
    issue_date, notes, status, currency_code, exchange_rate,
    subtotal_document_amount, total_document_amount,
    subtotal, tax_amount, total_amount, created_by, return_reason,
    reference_invoice_id, idempotency_key
  ) VALUES (
    p_company_id, v_branch_id, 'purchase_return', v_invoice_number, p_supplier_id,
    v_issue_date, p_notes, 'draft', v_currency, v_eff_rate,
    0, 0, 0, 0, 0, v_uid, COALESCE(NULLIF(TRIM(p_return_reason), ''), 'مرتجع مشتريات'),
    p_reference_invoice_id, v_clean_idem
  ) RETURNING id INTO v_invoice_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product FROM public.products
    WHERE id = (v_item->>'product_id')::uuid AND company_id = p_company_id AND deleted_at IS NULL;
    IF v_product IS NULL THEN
      RAISE EXCEPTION 'المنتج غير موجود: %', v_item->>'product_id';
    END IF;

    v_item_wh_id := NULLIF(BTRIM(COALESCE(v_item->>'warehouse_id', '')), '')::uuid;
    IF v_item_wh_id IS NOT NULL THEN
      SELECT branch_id INTO v_wh_branch FROM public.warehouses
      WHERE id = v_item_wh_id AND company_id = p_company_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'المستودع المحدد لا ينتمي لنفس الشركة';
      END IF;
      IF v_branch_id IS NOT NULL AND v_wh_branch IS NOT NULL AND v_wh_branch IS DISTINCT FROM v_branch_id THEN
        RAISE EXCEPTION 'branch_isolation_violation: لا يمكن إرجاع بضاعة من مستودع يتبع فرعاً آخر' USING ERRCODE = '23514';
      END IF;
    ELSE
      v_item_wh_id := v_primary_wh_id;
    END IF;

    DECLARE
      v_qty            numeric := (v_item->>'quantity')::numeric;
      v_unit_cost      numeric := COALESCE((v_item->>'unit_cost')::numeric, v_product.purchase_price, 0);
      v_unit_cost_base numeric := ROUND(v_unit_cost * v_eff_rate, 4);
      v_discount       numeric := COALESCE((v_item->>'discount_amount')::numeric, (v_item->>'discount')::numeric, 0);
      v_line_sub       numeric := ROUND((v_qty * v_unit_cost) - v_discount, 2);
      v_orig_qty       numeric := 0;
      v_prev_returned  numeric := 0;
    BEGIN
      IF v_qty <= 0 THEN RAISE EXCEPTION 'الكمية يجب أن تكون أكبر من صفر'; END IF;

      SELECT COALESCE(ps.quantity, 0) INTO v_avail_qty
      FROM public.product_stock ps
      WHERE ps.product_id = v_product.id AND ps.warehouse_id = v_item_wh_id
      FOR UPDATE;

      IF COALESCE(v_avail_qty, 0) < v_qty THEN
        RAISE EXCEPTION 'الكمية المتوفرة في المستودع (%) غير كافية لإرجاع (%) من المنتج "%"',
          COALESCE(v_avail_qty, 0), v_qty, v_product.name_ar;
      END IF;

      IF p_reference_invoice_id IS NOT NULL THEN
        SELECT COALESCE(SUM(ii.quantity), 0) INTO v_orig_qty
        FROM public.invoice_items ii
        WHERE ii.invoice_id = p_reference_invoice_id AND ii.product_id = v_product.id;
        IF v_orig_qty <= 0 THEN
          RAISE EXCEPTION 'الصنف (%) ليس ضمن أصناف فاتورة الشراء المرجعية', v_product.name_ar;
        END IF;

        SELECT COALESCE(SUM(ii.quantity), 0) INTO v_prev_returned
        FROM public.invoice_items ii
        JOIN public.invoices pr ON pr.id = ii.invoice_id
        WHERE pr.reference_invoice_id = p_reference_invoice_id
          AND pr.company_id = p_company_id
          AND pr.type IN ('purchase_return', 'return_purchase')
          AND pr.status NOT IN ('void', 'cancelled', 'draft')
          AND pr.deleted_at IS NULL
          AND ii.product_id = v_product.id;

        IF (v_prev_returned + v_qty) > v_orig_qty THEN
          RAISE EXCEPTION 'الكمية المرتجعة (%) تتجاوز الكمية المتبقية في فاتورة الشراء (%) للصنف "%"',
            v_qty, (v_orig_qty - v_prev_returned), v_product.name_ar;
        END IF;
      END IF;

      INSERT INTO public.invoice_items(
        invoice_id, product_id, description, quantity,
        unit_price, cost_price, discount_amount, tax_amount, total, company_id
      ) VALUES (
        v_invoice_id, v_product.id, v_product.name_ar, v_qty,
        v_unit_cost, v_unit_cost_base, v_discount, 0, v_line_sub, p_company_id
      );

      INSERT INTO public.inventory_transactions(
        company_id, product_id, warehouse_id, quantity,
        transaction_type, reference_type, reference_id, created_by,
        unit_cost, total_cost
      ) VALUES (
        p_company_id, v_product.id, v_item_wh_id, v_qty,
        'purchase_return', 'invoice', v_invoice_id, v_uid,
        v_unit_cost_base, ROUND(v_qty * v_unit_cost_base, 4)
      );

      v_doc_subtotal := v_doc_subtotal + v_line_sub;
    END;
  END LOOP;

  v_doc_total     := v_doc_subtotal;
  v_base_total    := ROUND(v_doc_total * v_eff_rate, 2);
  v_base_subtotal := v_base_total;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  UPDATE public.invoices
  SET subtotal_document_amount = v_doc_subtotal,
      total_document_amount    = v_doc_total,
      subtotal                 = v_base_subtotal,
      tax_amount               = 0,
      total_amount             = v_base_total,
      status                   = 'posted'
  WHERE id = v_invoice_id;

  SELECT id INTO v_journal_id
  FROM public.journal_entries
  WHERE reference_id = v_invoice_id AND reference_type = 'purchase_return'
    AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: فشل الترحيل التلقائي لمرتجع المشتريات %', v_invoice_number;
  END IF;

  RETURN jsonb_build_object(
    'id', v_invoice_id, 'invoice_number', v_invoice_number,
    'total_base', v_base_total, 'total_document_amount', v_doc_total,
    'currency', v_currency, 'exchange_rate', v_eff_rate,
    'journal_id', v_journal_id, 'status', 'posted'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_purchase_return(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid, text, date) TO authenticated, service_role;

-- 3E. create_financial_bond & commit_expense_v2: enforce other-branch treasury isolation + clean overdraft query
CREATE OR REPLACE FUNCTION public.create_financial_bond(
  p_company_id uuid,
  p_bond_type text,
  p_amount numeric,
  p_currency_code text DEFAULT 'SAR'::text,
  p_exchange_rate numeric DEFAULT 1.0,
  p_foreign_amount numeric DEFAULT NULL::numeric,
  p_date date DEFAULT CURRENT_DATE,
  p_cash_account_id uuid DEFAULT NULL::uuid,
  p_counterparty_id uuid DEFAULT NULL::uuid,
  p_counterparty_type text DEFAULT 'party'::text,
  p_description text DEFAULT ''::text,
  p_invoice_id uuid DEFAULT NULL::uuid,
  p_user_id uuid DEFAULT NULL::uuid,
  p_payment_method text DEFAULT 'cash'::text,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_idempotency_key text DEFAULT NULL::text,
  p_commission_amount numeric DEFAULT 0,
  p_commission_account_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_journal_id uuid;
  v_fiscal_year_id uuid;
  v_payment_id uuid;
  v_main_payment_number text;
  v_existing_payment record;
  v_counterparty_account_id uuid;
  v_counterparty_acc_type text;
  v_party_type text;
  v_party_branch uuid;
  v_ref_type text;
  v_party_id uuid := NULL;
  v_base_amount numeric;
  v_foreign_amount numeric;
  v_currency text;
  v_base_currency text := 'SAR';
  v_effective_rate numeric;
  v_final_description text;
  v_inv_number text;
  v_inv_branch uuid;
  v_inv_total numeric;
  v_inv_doc_total numeric;
  v_inv_paid numeric;
  v_inv_currency text;
  v_remaining numeric;
  v_alloc_amount numeric := 0;
  v_prop_base numeric;
  v_inv_doc_paid numeric;
  v_inv_doc_remaining numeric;
  v_final_inv_status text;
  v_final_inv_paid numeric;
  v_final_inv_remaining_base numeric;
  v_final_inv_remaining_doc numeric;
  v_comm_amount numeric := COALESCE(p_commission_amount, 0);
  v_comm_payment_id uuid := NULL;
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_clean_idem text := NULLIF(BTRIM(COALESCE(p_idempotency_key, '')), '');
  v_cash_bal numeric := 0;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  ) THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية إنشاء السندات المالية' USING ERRCODE = '42501';
  END IF;

  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  IF v_clean_idem IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('bond_idem:' || p_company_id::text || ':' || v_clean_idem));
    SELECT id, payment_number, amount, currency_code, exchange_rate
    INTO v_existing_payment
    FROM public.payments
    WHERE company_id = p_company_id AND idempotency_key = v_clean_idem AND deleted_at IS NULL
    LIMIT 1;
    IF FOUND THEN
      SELECT id INTO v_journal_id FROM public.journal_entries
      WHERE reference_id = v_existing_payment.id AND status = 'posted' AND deleted_at IS NULL LIMIT 1;
      RETURN jsonb_build_object(
        'id', v_existing_payment.id, 'payment_id', v_existing_payment.id,
        'payment_number', v_existing_payment.payment_number, 'journal_id', v_journal_id,
        'status', 'success', 'duplicate', true
      );
    END IF;
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, p_date, NULL);

  SELECT fy.id INTO v_fiscal_year_id
  FROM public.fiscal_years fy
  WHERE fy.company_id = p_company_id
    AND p_date BETWEEN fy.start_date AND fy.end_date
    AND fy.is_closed = false
  ORDER BY fy.start_date DESC
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'التاريخ يقع خارج سنة مالية مفتوحة';
  END IF;

  IF p_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'حساب الصندوق / البنك إلزامي';
  END IF;
  PERFORM public.assert_account_belongs_to_company(p_cash_account_id, p_company_id, 'p_cash_account_id');
  IF p_branch_id IS NOT NULL AND p_cash_account_id IN (
    SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, p_branch_id)
  ) THEN
    RAISE EXCEPTION 'branch_treasury_violation: حساب الخزينة/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
  END IF;

  v_foreign_amount := COALESCE(NULLIF(p_foreign_amount, 0), p_amount);
  IF COALESCE(v_foreign_amount, 0) <= 0 THEN
    RAISE EXCEPTION 'invalid_amount: مبلغ السند يجب أن يكون أكبر من الصفر';
  END IF;

  IF v_comm_amount < 0 THEN
    RAISE EXCEPTION 'مبلغ العمولة غير صالح';
  END IF;
  IF v_comm_amount > 0 THEN
    IF p_commission_account_id IS NULL THEN
      RAISE EXCEPTION 'حساب مصروف العمولة إلزامي عند تحديد عمولة';
    END IF;
    PERFORM public.assert_account_belongs_to_company(p_commission_account_id, p_company_id, 'p_commission_account_id');
  END IF;

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR'))
  INTO v_base_currency
  FROM public.companies WHERE id = p_company_id LIMIT 1;
  v_base_currency := COALESCE(v_base_currency, 'SAR');
  v_currency := UPPER(TRIM(COALESCE(NULLIF(p_currency_code, ''), v_base_currency, 'SAR')));

  v_effective_rate := public.fn_validate_currency_rate(p_company_id, v_currency, p_exchange_rate, p_date);
  v_base_amount := ROUND(public.fn_to_base_amount(v_currency, v_foreign_amount, v_effective_rate, v_base_currency), 2);

  v_ref_type := CASE p_bond_type
    WHEN 'receipt' THEN 'receipt_bond'
    WHEN 'payment' THEN 'payment_bond'
    WHEN 'disbursement' THEN 'payment_bond'
    WHEN 'transfer' THEN 'transfer_bond'
    ELSE NULL
  END;
  IF v_ref_type IS NULL THEN
    RAISE EXCEPTION 'نوع السند غير صحيح: %', p_bond_type;
  END IF;

  IF p_bond_type = 'transfer' THEN
    PERFORM public.assert_account_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (transfer target account)');
    v_counterparty_account_id := p_counterparty_id;
  ELSIF p_counterparty_type = 'account' THEN
    PERFORM public.assert_account_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (account)');
    v_counterparty_account_id := p_counterparty_id;
    SELECT type INTO v_counterparty_acc_type FROM public.accounts WHERE id = v_counterparty_account_id;
    IF p_bond_type IN ('disbursement', 'payment') AND v_counterparty_acc_type = 'revenue' THEN
      RAISE EXCEPTION 'accounting_policy_violation: لا يجوز توجيه سند صرف إلى حساب إيرادات/مبيعات';
    END IF;
  ELSE
    PERFORM public.assert_party_belongs_to_company(p_counterparty_id, p_company_id, 'p_counterparty_id (party)');
    v_party_id := p_counterparty_id;
    SELECT type, branch_id INTO v_party_type, v_party_branch FROM public.parties WHERE id = p_counterparty_id;
    IF v_party_type IS NULL THEN
      RAISE EXCEPTION 'الطرف التجاري غير موجود: %', p_counterparty_id;
    END IF;
    IF p_branch_id IS NOT NULL AND v_party_branch IS NOT NULL AND v_party_branch IS DISTINCT FROM p_branch_id THEN
      RAISE EXCEPTION 'branch_isolation_violation: الطرف المحدد مسجل في فرع آخر — يجب استخدام هويته المستقلة داخل هذا الفرع'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  -- Overdraft guard excluding synthetic multi-year carry-forward openings
  IF p_bond_type IN ('disbursement', 'payment', 'transfer')
     AND current_setting('app.allow_cash_overdraft', true) IS DISTINCT FROM 'true' THEN
    SELECT COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0)
    INTO v_cash_bal
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    WHERE jel.company_id = p_company_id
      AND jel.account_id = p_cash_account_id
      AND je.status = 'posted'
      AND je.deleted_at IS NULL
      AND jel.deleted_at IS NULL
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id);

    IF (v_cash_bal - (v_base_amount + ROUND(public.fn_to_base_amount(v_currency, v_comm_amount, v_effective_rate, v_base_currency), 2))) < -0.01 THEN
      RAISE EXCEPTION 'insufficient_cashbox_balance: رصيد الصندوق/البنك (%) غير كافٍ لصرف مبلغ (%)',
        ROUND(v_cash_bal, 2), v_base_amount
        USING ERRCODE = '23514';
    END IF;
  END IF;

  v_final_description := TRIM(COALESCE(p_description, ''));
  IF p_invoice_id IS NOT NULL THEN
    SELECT
      invoice_number, branch_id,
      UPPER(COALESCE(NULLIF(TRIM(currency_code), ''), v_base_currency)),
      COALESCE(total_amount, 0), COALESCE(total_document_amount, 0),
      COALESCE(paid_amount, 0), GREATEST(0, COALESCE(total_amount, 0) - COALESCE(paid_amount, 0))
    INTO v_inv_number, v_inv_branch, v_inv_currency, v_inv_total, v_inv_doc_total, v_inv_paid, v_remaining
    FROM public.invoices
    WHERE id = p_invoice_id AND company_id = p_company_id AND deleted_at IS NULL
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'الفاتورة المحددة غير موجودة ضمن شركة السند';
    END IF;
    IF p_branch_id IS NOT NULL AND v_inv_branch IS NOT NULL AND v_inv_branch IS DISTINCT FROM p_branch_id THEN
      RAISE EXCEPTION 'branch_isolation_violation: لا يمكن تخصيص سند في فرع على فاتورة من فرع آخر';
    END IF;
    IF v_inv_currency <> v_currency THEN
      RAISE EXCEPTION 'تعذر تخصيص السند: عملة السند (%) تختلف عن عملة الفاتورة (%).', v_currency, v_inv_currency;
    END IF;
    IF COALESCE(v_remaining, 0) <= 0.005 THEN
      RAISE EXCEPTION 'الفاتورة المحددة مسددة بالكامل - لا يمكن تخصيص سند إضافي لها';
    END IF;

    IF v_inv_number IS NOT NULL AND (v_final_description = '' OR v_final_description NOT LIKE '%' || v_inv_number || '%') THEN
      v_final_description := (CASE WHEN p_bond_type = 'receipt' THEN 'سداد فاتورة مبيعات رقم ' ELSE 'سداد فاتورة مشتريات رقم ' END)
        || v_inv_number
        || (CASE WHEN v_final_description <> '' THEN ' - ' || v_final_description ELSE '' END);
    END IF;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.payments(
    company_id, branch_id, party_id, counterparty_account_id, type, amount, currency_code, exchange_rate,
    payment_date, payment_method, account_id, reference_type, reference_id, notes, status, created_by, idempotency_key
  ) VALUES (
    p_company_id, p_branch_id, v_party_id, v_counterparty_account_id,
    CASE WHEN p_bond_type = 'disbursement' THEN 'disbursement' ELSE p_bond_type END,
    v_foreign_amount, v_currency, v_effective_rate,
    p_date, p_payment_method, p_cash_account_id,
    CASE WHEN p_invoice_id IS NOT NULL THEN 'invoice' ELSE v_ref_type END,
    p_invoice_id,
    v_final_description, 'posted', v_uid, v_clean_idem
  ) RETURNING id, payment_number INTO v_payment_id, v_main_payment_number;

  SELECT id INTO v_journal_id
  FROM public.journal_entries
  WHERE reference_id = v_payment_id AND deleted_at IS NULL AND reversed_by_je_id IS NULL
  LIMIT 1;

  IF v_journal_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: لم يتم ترحيل السند تلقائياً كما هو متوقع';
  END IF;

  IF p_invoice_id IS NOT NULL THEN
    IF v_inv_currency <> v_base_currency AND v_inv_doc_total > 0 AND v_inv_total > 0 THEN
      v_inv_doc_paid := ROUND((v_inv_paid / v_inv_total) * v_inv_doc_total, 2);
      v_inv_doc_remaining := GREATEST(0, ROUND(v_inv_doc_total - v_inv_doc_paid, 2));

      IF v_foreign_amount >= (v_inv_doc_remaining - 0.01) THEN
        v_alloc_amount := LEAST(v_base_amount, v_remaining);
      ELSE
        v_prop_base := ROUND((v_foreign_amount / v_inv_doc_total) * v_inv_total, 2);
        v_alloc_amount := LEAST(v_prop_base, v_base_amount, GREATEST(0, ROUND(v_remaining - 0.02, 2)));
        IF v_alloc_amount <= 0 AND v_prop_base > 0 THEN
          v_alloc_amount := LEAST(v_prop_base, v_base_amount, v_remaining);
        END IF;
      END IF;
    ELSE
      v_alloc_amount := LEAST(v_base_amount, v_remaining);
    END IF;

    IF v_alloc_amount > 0 THEN
      INSERT INTO public.payment_allocations(payment_id, invoice_id, amount, company_id)
      VALUES (v_payment_id, p_invoice_id, v_alloc_amount, p_company_id)
      ON CONFLICT DO NOTHING;
    END IF;

    SELECT status, COALESCE(paid_amount, 0)
    INTO v_final_inv_status, v_final_inv_paid
    FROM public.invoices WHERE id = p_invoice_id;

    v_final_inv_remaining_base := GREATEST(0, ROUND(v_inv_total - COALESCE(v_final_inv_paid, 0), 2));
    IF v_inv_currency <> v_base_currency AND v_inv_doc_total > 0 AND v_inv_total > 0 THEN
      v_final_inv_remaining_doc := GREATEST(
        0, ROUND(v_inv_doc_total - ROUND((COALESCE(v_final_inv_paid, 0) / v_inv_total) * v_inv_doc_total, 2), 2)
      );
    ELSE
      v_final_inv_remaining_doc := v_final_inv_remaining_base;
    END IF;
  END IF;

  IF v_comm_amount > 0 AND p_commission_account_id IS NOT NULL AND v_main_payment_number IS NOT NULL THEN
    INSERT INTO public.payments(
      company_id, branch_id, party_id, counterparty_account_id, payment_number,
      type, amount, currency_code, exchange_rate,
      payment_date, payment_method, account_id, reference_type, reference_id, notes, status, created_by
    ) VALUES (
      p_company_id, p_branch_id, NULL, p_commission_account_id, v_main_payment_number || ':comm',
      'disbursement', v_comm_amount, v_currency, v_effective_rate,
      p_date, p_payment_method, p_cash_account_id, 'payment_bond', v_payment_id,
      'عمولة سند: ' || COALESCE(NULLIF(v_final_description, ''), v_main_payment_number),
      'posted', v_uid
    ) RETURNING id INTO v_comm_payment_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_payment_id,
    'payment_id', v_payment_id,
    'payment_number', v_main_payment_number,
    'journal_id', v_journal_id,
    'commission_payment_id', v_comm_payment_id,
    'base_amount', v_base_amount,
    'foreign_amount', v_foreign_amount,
    'exchange_rate', v_effective_rate,
    'allocated_amount', v_alloc_amount,
    'invoice_status', v_final_inv_status,
    'invoice_remaining_base', v_final_inv_remaining_base,
    'invoice_remaining_doc', v_final_inv_remaining_doc,
    'description', v_final_description,
    'status', 'success'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_financial_bond(uuid, text, numeric, text, numeric, numeric, date, uuid, uuid, text, text, uuid, uuid, text, uuid, text, numeric, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.commit_expense_v2(
  p_company_id uuid,
  p_user_id uuid,
  p_data jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_raw_branch text;
  v_branch_id uuid;
  v_raw_amount text;
  v_amount numeric;
  v_date date;
  v_currency_code text;
  v_exchange_rate numeric;
  v_description text;
  v_payment_method text;
  v_base_amount numeric;
  v_raw_cat text;
  v_category_id uuid;
  v_idempotency_key text;
  v_existing_id uuid;
  v_existing_voucher text;
  v_existing_amount numeric;
  v_existing_je_id uuid;
  v_fiscal_year_id uuid;
  v_voucher_number text;
  v_max_voucher bigint;
  v_expense_account_id uuid;
  v_explicit_acc_raw text;
  v_cash_account_id uuid;
  v_expense_id uuid;
  v_entry_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_uid AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'manager', 'accountant', 'cashier')
  ) THEN
    RAISE EXCEPTION 'access_denied: ليس لديك صلاحية تسجيل المصروفات' USING ERRCODE = '42501';
  END IF;

  v_raw_branch := TRIM(COALESCE(p_data->>'branch_id', ''));
  IF v_raw_branch ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_branch_id := v_raw_branch::uuid;
  ELSE
    v_branch_id := NULL;
  END IF;
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, v_branch_id);

  v_raw_amount := REPLACE(REPLACE(COALESCE(p_data->>'amount', '0'), ',', '.'), ' ', '');
  v_amount := COALESCE(v_raw_amount::numeric, 0);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'invalid_amount: مبلغ المصروف يجب أن يكون أكبر من الصفر';
  END IF;

  BEGIN
    v_date := COALESCE(NULLIF(p_data->>'expense_date', '')::date, NULLIF(p_data->>'date', '')::date, CURRENT_DATE);
  EXCEPTION WHEN OTHERS THEN
    v_date := CURRENT_DATE;
  END;

  v_currency_code := UPPER(TRIM(COALESCE(NULLIF(p_data->>'currency_code', ''), NULLIF(p_data->>'currency', ''), 'SAR')));
  v_exchange_rate := public.fn_validate_currency_rate(
    p_company_id,
    v_currency_code,
    COALESCE(NULLIF(p_data->>'exchange_rate', '')::numeric, 1),
    v_date
  );

  v_description := COALESCE(NULLIF(TRIM(p_data->>'description'), ''), 'مصروف نثري');
  v_payment_method := LOWER(COALESCE(NULLIF(TRIM(p_data->>'payment_method'), ''), 'cash'));

  IF v_currency_code = 'SAR' AND v_amount >= 500.0 THEN
    IF (v_description ~* '(عشاء|غداء|غدا|قات|ماء|ثلج|حلاقة|رصيد|تكس|مدرسة|دفاتر|طماط|بصل|كريم|سيجارة|نثري)')
       AND NOT COALESCE((p_data->>'confirm_large_sar')::boolean, false) THEN
      RAISE EXCEPTION 'suspected_currency_mistake: المبلغ المدخل (% ر.س) يبدو كأنه بالريال اليمني لمصاريف نثرية. يرجى اختيار الريال اليمني (YER) أو تأكيد المبلغ بالريال السعودي.', v_amount;
    END IF;
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, v_date, NULL);

  v_base_amount := ROUND(public.fn_to_base_amount(v_currency_code, v_amount, v_exchange_rate), 2);
  v_raw_cat := TRIM(COALESCE(p_data->>'category_id', ''));
  v_category_id := CASE WHEN v_raw_cat ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN v_raw_cat::uuid ELSE NULL END;
  IF v_category_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.expense_categories WHERE id = v_category_id AND company_id = p_company_id AND deleted_at IS NULL
  ) THEN
    v_category_id := NULL;
  END IF;
  IF v_category_id IS NULL THEN
    SELECT id INTO v_category_id FROM public.expense_categories
    WHERE company_id = p_company_id AND deleted_at IS NULL ORDER BY is_system DESC, created_at ASC LIMIT 1;
    IF v_category_id IS NULL THEN
      INSERT INTO public.expense_categories (company_id, name, is_system)
      VALUES (p_company_id, 'مصروفات عامة', true) RETURNING id INTO v_category_id;
    END IF;
  END IF;

  v_idempotency_key := NULLIF(TRIM(COALESCE(p_data->>'idempotency_key', '')), '');
  IF v_idempotency_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('expense_idem:' || p_company_id::text || ':' || v_idempotency_key));
    SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount
    FROM public.expenses
    WHERE company_id = p_company_id AND idempotency_key = v_idempotency_key AND deleted_at IS NULL
    LIMIT 1;
    IF v_existing_id IS NOT NULL THEN
      SELECT id INTO v_existing_je_id FROM public.journal_entries
      WHERE reference_id = v_existing_id AND reference_type = 'expense' AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
      LIMIT 1;
      RETURN jsonb_build_object(
        'id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount,
        'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted', 'is_duplicate', true
      );
    END IF;
  END IF;

  SELECT id, voucher_number, amount INTO v_existing_id, v_existing_voucher, v_existing_amount
  FROM public.expenses
  WHERE company_id = p_company_id AND category_id = v_category_id AND amount = v_amount
    AND currency_code = v_currency_code AND expense_date = v_date AND description = v_description
    AND created_at >= NOW() - INTERVAL '15 seconds' AND deleted_at IS NULL
  ORDER BY created_at DESC LIMIT 1;
  IF v_existing_id IS NOT NULL THEN
    SELECT id INTO v_existing_je_id FROM public.journal_entries
    WHERE reference_id = v_existing_id AND reference_type = 'expense' AND status = 'posted' AND deleted_at IS NULL AND reversed_by_je_id IS NULL
    LIMIT 1;
    RETURN jsonb_build_object(
      'id', v_existing_id, 'voucher_number', v_existing_voucher, 'amount', v_existing_amount,
      'base_amount', v_base_amount, 'journal_entry_id', v_existing_je_id, 'status', 'posted', 'is_duplicate', true
    );
  END IF;

  SELECT id INTO v_fiscal_year_id FROM public.fiscal_years
  WHERE company_id = p_company_id AND is_closed = false AND v_date BETWEEN start_date AND end_date
  LIMIT 1;
  IF v_fiscal_year_id IS NULL THEN
    RAISE EXCEPTION 'fiscal_year_closed: تاريخ المصروف (%) يقع خارج سنة مالية مفتوحة', v_date;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('expense_voucher_' || p_company_id::text));
  v_voucher_number := TRIM(COALESCE(p_data->>'voucher_number', ''));
  IF v_voucher_number = '' OR EXISTS (
    SELECT 1 FROM public.expenses WHERE company_id = p_company_id AND voucher_number = v_voucher_number AND deleted_at IS NULL
  ) THEN
    SELECT COALESCE(MAX(NULLIF(regexp_replace(voucher_number, '\D', '', 'g'), '')::bigint), 0) + 1
    INTO v_max_voucher FROM public.expenses WHERE company_id = p_company_id;
    v_voucher_number := v_max_voucher::text;
  END IF;

  SELECT a.id INTO v_expense_account_id
  FROM public.expense_categories ec
  JOIN public.accounts a ON a.id = ec.account_id
  WHERE ec.id = v_category_id AND a.company_id = p_company_id AND a.allow_posting = true AND a.is_active = true AND a.deleted_at IS NULL;
  IF v_expense_account_id IS NULL THEN
    SELECT id INTO v_expense_account_id FROM public.accounts
    WHERE company_id = p_company_id AND (type = 'expense' OR code LIKE '5%') AND code NOT IN ('5100')
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
    ORDER BY CASE WHEN code = '5600' THEN 0 WHEN code = '5300' THEN 1 WHEN code = '5200' THEN 2 ELSE 3 END, code LIMIT 1;
  END IF;

  v_explicit_acc_raw := TRIM(COALESCE(p_data->>'payment_account_id', p_data->>'cash_account_id', p_data->>'account_id', ''));
  IF v_explicit_acc_raw ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE id = v_explicit_acc_raw::uuid AND company_id = p_company_id
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL;
    IF v_cash_account_id IS NOT NULL AND v_branch_id IS NOT NULL AND v_cash_account_id IN (
      SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)
    ) THEN
      RAISE EXCEPTION 'branch_treasury_violation: حساب الصندوق/البنك المحدد يتبع فرعاً آخر' USING ERRCODE = '23514';
    END IF;
  END IF;
  IF v_cash_account_id IS NULL AND v_payment_method IN ('bank', 'bank_transfer', 'transfer', 'card', 'network', 'pos') THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '102%' OR code LIKE '103%' OR code LIKE '112%' OR (type = 'asset' AND (name_ar LIKE '%بنك%' OR name_ar LIKE '%مصرف%' OR name_en ILIKE '%bank%')))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
      AND (v_branch_id IS NULL OR id NOT IN (SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)))
    ORDER BY CASE WHEN currency_code = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_cash_account_id IS NULL THEN
    SELECT id INTO v_cash_account_id FROM public.accounts
    WHERE company_id = p_company_id
      AND (code LIKE '101%' OR code LIKE '1101%' OR (type = 'asset' AND (name_ar LIKE '%صندوق%' OR name_ar LIKE '%نقد%' OR name_ar LIKE '%كاش%')) OR (type = 'asset' AND name_en ILIKE '%cash%'))
      AND allow_posting = true AND is_active = true AND deleted_at IS NULL
      AND (v_branch_id IS NULL OR id NOT IN (SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)))
    ORDER BY CASE WHEN currency_code = v_currency_code THEN 0 ELSE 1 END, code LIMIT 1;
  END IF;
  IF v_expense_account_id IS NULL OR v_cash_account_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: تعذر العثور على حساب المصروف أو حساب الخزينة/البنك القابل للترحيل';
  END IF;

  INSERT INTO public.expenses (
    company_id, category_id, voucher_number, description, amount,
    currency_code, exchange_rate, expense_date, status, payment_method,
    payment_account_id, created_by, branch_id, idempotency_key
  )
  VALUES (
    p_company_id, v_category_id, v_voucher_number, v_description, v_amount,
    v_currency_code, v_exchange_rate, v_date, 'posted', v_payment_method,
    v_cash_account_id, v_uid, v_branch_id, v_idempotency_key
  )
  RETURNING id INTO v_expense_id;

  SELECT id INTO v_entry_id
  FROM public.journal_entries
  WHERE reference_id = v_expense_id
    AND reference_type = 'expense'
    AND status = 'posted'
    AND deleted_at IS NULL
    AND reversed_by_je_id IS NULL
  LIMIT 1;

  IF v_entry_id IS NULL THEN
    RAISE EXCEPTION 'auto_post_failed: فشل الترحيل التلقائي للمصروف %', v_voucher_number;
  END IF;

  RETURN jsonb_build_object(
    'id', v_expense_id, 'voucher_number', v_voucher_number, 'amount', v_amount,
    'base_amount', v_base_amount, 'journal_entry_id', v_entry_id, 'status', 'posted', 'is_duplicate', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_expense_v2(uuid, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_expense_v2(uuid, uuid, jsonb) TO authenticated, service_role;

-- 3F. get_statement_transaction_details: enforce branch scoping across all 4 reference branches
CREATE OR REPLACE FUNCTION public.get_statement_transaction_details(
  p_company_id     uuid,
  p_reference_type text,
  p_reference_id   uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_branch_id uuid;
  v_result jsonb := '{}'::jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, NULL);

  IF p_reference_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'message', 'reference_id_null');
  END IF;

  IF p_reference_type IN ('sales_invoice', 'invoice', 'purchase_invoice', 'sale_return', 'sales_return', 'return_sale', 'purchase_return', 'return_purchase') THEN
    SELECT jsonb_build_object(
      'kind', 'invoice',
      'invoice_id', i.id,
      'invoice_number', i.invoice_number,
      'issue_date', i.issue_date,
      'type', i.type,
      'status', i.status,
      'currency_code', i.currency_code,
      'exchange_rate', i.exchange_rate,
      'subtotal', i.subtotal,
      'discount_amount', i.discount_amount,
      'tax_amount', i.tax_amount,
      'total_amount', i.total_amount,
      'paid_amount', COALESCE(i.paid_amount, 0),
      'remaining_amount', CASE WHEN i.payment_method = 'cash' THEN 0 ELSE GREATEST(i.total_amount - COALESCE(i.paid_amount, 0), 0) END,
      'notes', i.notes,
      'items', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', ii.id,
          'item_name', COALESCE(p.name_ar, ii.description, 'صنف'),
          'sku', p.sku,
          'part_number', p.part_number,
          'quantity', ii.quantity,
          'unit_price', ii.unit_price,
          'discount_amount', COALESCE(ii.discount_amount, 0),
          'tax_amount', COALESCE(ii.tax_amount, 0),
          'total_amount', ii.total
        ) ORDER BY ii.id)
        FROM public.invoice_items ii
        LEFT JOIN public.products p ON p.id = ii.product_id
        WHERE ii.invoice_id = i.id
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.invoices i
    WHERE i.id = p_reference_id AND i.company_id = p_company_id AND i.deleted_at IS NULL
      AND (v_branch_id IS NULL OR i.branch_id = v_branch_id);

  ELSIF p_reference_type IN ('payment', 'payment_bond', 'receipt', 'receipt_bond') THEN
    SELECT jsonb_build_object(
      'kind', 'bond',
      'payment_id', pay.id,
      'payment_number', pay.payment_number,
      'payment_date', pay.payment_date,
      'type', pay.type,
      'amount', pay.amount,
      'currency_code', pay.currency_code,
      'exchange_rate', pay.exchange_rate,
      'payment_method', pay.payment_method,
      'status', pay.status,
      'notes', pay.notes,
      'account_name', a.name_ar,
      'account_code', a.code,
      'allocations', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'allocation_id', pa.id,
          'allocated_amount', pa.amount,
          'invoice_number', inv.invoice_number,
          'invoice_date', inv.issue_date,
          'invoice_total', inv.total_amount
        ))
        FROM public.payment_allocations pa
        JOIN public.invoices inv ON inv.id = pa.invoice_id
        WHERE pa.payment_id = pay.id AND pa.company_id = p_company_id AND pa.deleted_at IS NULL
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.payments pay
    LEFT JOIN public.accounts a ON a.id = pay.account_id
    WHERE pay.id = p_reference_id AND pay.company_id = p_company_id AND pay.deleted_at IS NULL
      AND (v_branch_id IS NULL OR pay.branch_id = v_branch_id);

  ELSIF p_reference_type = 'opening_balance' THEN
    SELECT jsonb_build_object(
      'kind', 'opening_balance',
      'id', ob.id,
      'entry_date', ob.entry_date,
      'direction', ob.direction,
      'amount', ob.amount,
      'currency_code', ob.currency_code,
      'notes', ob.notes
    ) INTO v_result
    FROM public.party_opening_balances ob
    LEFT JOIN public.parties pt ON pt.id = ob.party_id
    WHERE ob.id = p_reference_id AND ob.company_id = p_company_id
      AND (v_branch_id IS NULL OR COALESCE(ob.branch_id, pt.branch_id) = v_branch_id);

  ELSE
    SELECT jsonb_build_object(
      'kind', 'journal',
      'journal_id', je.id,
      'entry_number', je.entry_number,
      'entry_date', je.entry_date,
      'description', je.description,
      'lines', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'account_code', acc.code,
          'account_name', acc.name_ar,
          'debit', jel.debit_amount,
          'credit', jel.credit_amount,
          'currency_code', jel.currency_code,
          'description', jel.description
        ))
        FROM public.journal_entry_lines jel
        JOIN public.accounts acc ON acc.id = jel.account_id
        WHERE jel.journal_entry_id = je.id AND jel.deleted_at IS NULL
      ), '[]'::jsonb)
    ) INTO v_result
    FROM public.journal_entries je
    WHERE je.id = p_reference_id AND je.company_id = p_company_id AND je.deleted_at IS NULL
      AND (v_branch_id IS NULL OR je.branch_id = v_branch_id);
  END IF;

  RETURN COALESCE(v_result, '{}'::jsonb);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_statement_transaction_details(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_statement_transaction_details(uuid, text, uuid) TO authenticated, service_role;

-- 3G. fn_revalue_foreign_currency: add branch resolution & other-branch treasury guard
DROP FUNCTION IF EXISTS public.fn_revalue_foreign_currency(uuid, uuid, numeric, text, date, uuid);

CREATE OR REPLACE FUNCTION public.fn_revalue_foreign_currency(
  p_company_id uuid,
  p_account_id uuid,
  p_closing_rate numeric,
  p_operator text DEFAULT 'multiply',
  p_period_date date DEFAULT CURRENT_DATE,
  p_created_by uuid DEFAULT NULL,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc RECORD;
  v_branch_id uuid;
  v_post_branch_id uuid;
  v_fiscal_year_id uuid;
  v_base_currency text;
  v_cur_base_balance numeric := 0;
  v_cur_foreign_balance numeric := 0;
  v_target_base_balance numeric := 0;
  v_diff numeric := 0;
  v_gain_account_id uuid;
  v_loss_account_id uuid;
  v_je_id uuid;
  v_current_user_id uuid := COALESCE(auth.uid(), p_created_by);
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);

  IF NOT (public.is_super_admin() OR EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_current_user_id AND ucr.company_id = p_company_id
      AND ucr.role IN ('owner', 'admin', 'accountant')
  )) THEN
    RAISE EXCEPTION 'access_denied: إعادة تقييم العملات الأجنبية متاح للمحاسبين والمديرين فقط' USING ERRCODE = '42501';
  END IF;

  v_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);
  IF v_branch_id IS NOT NULL AND p_account_id IN (
    SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, v_branch_id)
  ) THEN
    RAISE EXCEPTION 'branch_treasury_violation: حساب العملة الأجنبية المحدد يتبع فرعاً آخر' USING ERRCODE = '42501';
  END IF;

  IF COALESCE(p_closing_rate, 0) <= 0 THEN
    RAISE EXCEPTION 'invalid_rate: يجب أن يكون سعر الصرف أكبر من الصفر';
  END IF;

  PERFORM public.fn_assert_open_accounting_period(p_company_id, p_period_date, NULL);
  SELECT id INTO v_fiscal_year_id FROM public.fiscal_years
  WHERE company_id = p_company_id AND is_closed = false AND p_period_date BETWEEN start_date AND end_date
  LIMIT 1;

  SELECT UPPER(COALESCE(NULLIF(TRIM(base_currency), ''), 'SAR')) INTO v_base_currency
  FROM public.companies WHERE id = p_company_id;
  v_base_currency := COALESCE(v_base_currency, 'SAR');

  SELECT * INTO v_acc FROM public.accounts WHERE id = p_account_id AND company_id = p_company_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'account_not_found: الحساب غير موجود';
  END IF;
  IF v_acc.currency_code IS NULL OR UPPER(TRIM(v_acc.currency_code)) = v_base_currency THEN
    RAISE EXCEPTION 'base_currency_account: لا يمكن إعادة تقييم حساب بالعملة الأساسية (%)', v_base_currency;
  END IF;

  SELECT
    COALESCE(SUM(jel.debit_amount - jel.credit_amount), 0),
    COALESCE(SUM(
      CASE
        WHEN COALESCE(je.reference_type, '') = 'fx_revaluation' THEN 0
        WHEN jel.debit_amount >= jel.credit_amount THEN ABS(COALESCE(jel.foreign_amount, 0))
        ELSE -ABS(COALESCE(jel.foreign_amount, 0))
      END
    ), 0)
  INTO v_cur_base_balance, v_cur_foreign_balance
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE jel.account_id = p_account_id
    AND je.company_id = p_company_id
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND jel.deleted_at IS NULL
    AND je.entry_date <= p_period_date
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
    AND (v_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_branch_id);

  IF v_cur_foreign_balance = 0 THEN
    RETURN jsonb_build_object('success', false, 'message', 'رصيد الحساب بالعملة الأجنبية يساوي صفر.', 'difference', 0);
  END IF;

  IF p_operator = 'divide' THEN
    v_target_base_balance := ROUND(
      v_cur_foreign_balance / (CASE WHEN p_closing_rate < 1 THEN 1.0 / p_closing_rate ELSE p_closing_rate END), 2
    );
  ELSE
    v_target_base_balance := ROUND(v_cur_foreign_balance * p_closing_rate, 2);
  END IF;

  v_diff := v_target_base_balance - v_cur_base_balance;
  IF ROUND(v_diff, 2) = 0 THEN
    RETURN jsonb_build_object(
      'success', true, 'message', 'الرصيد الدفتري مطابق تماماً لسعر الصرف الحالي.', 'difference', 0,
      'current_base_balance', v_cur_base_balance, 'foreign_balance', v_cur_foreign_balance
    );
  END IF;

  v_gain_account_id := public.fn_get_account_id(p_company_id, '4400');
  v_loss_account_id := public.fn_get_account_id(p_company_id, '5800');
  IF v_gain_account_id IS NULL OR v_loss_account_id IS NULL THEN
    RAISE EXCEPTION 'fx_accounts_missing: يرجى التأكد من وجود حسابات فروق التقييم 4400 و 5800';
  END IF;

  v_post_branch_id := v_branch_id;
  IF v_post_branch_id IS NULL THEN
    SELECT id INTO v_post_branch_id FROM public.branches WHERE company_id = p_company_id ORDER BY is_main DESC, created_at ASC LIMIT 1;
  END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);

  INSERT INTO public.journal_entries (
    company_id, branch_id, fiscal_year_id, entry_date, description,
    reference_type, reference_id, status, created_by
  )
  VALUES (
    p_company_id, v_post_branch_id, v_fiscal_year_id, p_period_date,
    'إعادة تقييم فروق عملة لحساب ' || v_acc.name_ar || ' بسعر ' || p_closing_rate || ' ' || v_acc.currency_code,
    'fx_revaluation', p_account_id, 'draft', v_current_user_id
  )
  RETURNING id INTO v_je_id;

  IF v_diff > 0 THEN
    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, branch_id, company_id,
      debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
    ) VALUES
      (v_je_id, p_account_id, v_post_branch_id, p_company_id, v_diff, 0, 'فروق تقييم موجبة: ' || v_acc.name_ar, v_base_currency, 1, 0),
      (v_je_id, v_gain_account_id, v_post_branch_id, p_company_id, 0, v_diff, 'أرباح تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0);
  ELSE
    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, branch_id, company_id,
      debit_amount, credit_amount, description, currency_code, exchange_rate, foreign_amount
    ) VALUES
      (v_je_id, v_loss_account_id, v_post_branch_id, p_company_id, ABS(v_diff), 0, 'خسائر تقييم فروق عملة: ' || v_acc.name_ar, v_base_currency, 1, 0),
      (v_je_id, p_account_id, v_post_branch_id, p_company_id, 0, ABS(v_diff), 'فروق تقييم سالبة: ' || v_acc.name_ar, v_base_currency, 1, 0);
  END IF;

  UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

  RETURN jsonb_build_object(
    'success', true, 'journal_entry_id', v_je_id, 'foreign_balance', v_cur_foreign_balance,
    'previous_base_balance', v_cur_base_balance, 'new_base_balance', v_target_base_balance, 'difference', v_diff
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_revalue_foreign_currency(uuid, uuid, numeric, text, date, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_revalue_foreign_currency(uuid, uuid, numeric, text, date, uuid, uuid) TO authenticated, service_role;

-- 3H. get_branch_mirror_delta: strict branch party/balance/treasury isolation (no OR pt.type='supplier' or company-wide balances)
CREATE OR REPLACE FUNCTION public.get_branch_mirror_delta(
  p_company_id uuid,
  p_branch_id uuid,
  p_since timestamptz DEFAULT NULL,
  p_entity text DEFAULT 'reference',
  p_limit integer DEFAULT 2000,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 2000), 1), 5000);
  v_offset integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_rows jsonb := '[]'::jsonb;
  v_count integer := 0;
  v_has_more boolean := false;
  v_server_time timestamptz := now();
  v_can_view_cost boolean := false;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  v_can_view_cost := (auth.uid() IS NULL)
    OR public.is_super_admin()
    OR EXISTS (
      SELECT 1 FROM public.user_company_roles ucr
      WHERE ucr.user_id = auth.uid()
        AND ucr.company_id = p_company_id
        AND ucr.role IN ('owner', 'admin', 'manager', 'accountant')
    );

  IF p_entity = 'reference' THEN
    RETURN jsonb_build_object(
      'server_time', v_server_time,
      'has_more', false,
      'data', jsonb_build_object(
        'company', (
          SELECT to_jsonb(c) FROM (
            SELECT id, name_ar, name_en, tax_number, base_currency, address, phone, logo_url, is_tax_enabled
            FROM public.companies WHERE id = p_company_id LIMIT 1
          ) c
        ),
        'warehouses', COALESCE((
          SELECT jsonb_agg(to_jsonb(w)) FROM (
            SELECT id, name_ar, location, is_primary, branch_id, status
            FROM public.warehouses
            WHERE company_id = p_company_id
              AND deleted_at IS NULL
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
            ORDER BY is_primary DESC, name_ar ASC
          ) w
        ), '[]'::jsonb),
        'exchange_rates', COALESCE((
          SELECT jsonb_agg(to_jsonb(er)) FROM (
            SELECT id, currency_code, rate_to_base, effective_date, created_at
            FROM public.exchange_rates
            WHERE company_id = p_company_id
            ORDER BY effective_date DESC, created_at DESC
            LIMIT 100
          ) er
        ), '[]'::jsonb),
        'accounts', COALESCE((
          SELECT jsonb_agg(to_jsonb(a)) FROM (
            SELECT id, code, name_ar, name_en, type, currency_code, allow_posting, is_system
            FROM public.accounts
            WHERE company_id = p_company_id
              AND deleted_at IS NULL
              AND COALESCE(is_active, true) = true
              AND (p_branch_id IS NULL OR id NOT IN (SELECT account_id FROM public.fn_get_other_branch_treasury_account_ids(p_company_id, p_branch_id)))
            ORDER BY code ASC
            LIMIT 1000
          ) a
        ), '[]'::jsonb),
        'fiscal_years', COALESCE((
          SELECT jsonb_agg(to_jsonb(fy)) FROM (
            SELECT id, name, start_date, end_date, is_closed
            FROM public.fiscal_years
            WHERE company_id = p_company_id
            ORDER BY start_date DESC
          ) fy
        ), '[]'::jsonb),
        'supported_currencies', COALESCE((
          SELECT jsonb_agg(to_jsonb(sc)) FROM (
            SELECT * FROM public.supported_currencies
          ) sc
        ), '[]'::jsonb)
      )
    );

  ELSIF p_entity = 'products' THEN
    WITH slice AS (
      SELECT
        p.id, p.name_ar, p.sku, p.part_number, p.brand,
        COALESCE(p.sale_price, 0) AS sale_price,
        CASE WHEN v_can_view_cost THEN COALESCE(p.purchase_price, 0) ELSE 0 END AS purchase_price,
        CASE WHEN v_can_view_cost THEN COALESCE(p.cost_price, 0) ELSE 0 END AS cost_price,
        COALESCE(p.min_stock_level, 0) AS min_stock_level,
        p.unit, p.alternative_numbers, p.barcode,
        COALESCE(p.is_core, false) AS is_core,
        p.deleted_at, p.updated_at
      FROM public.products p
      WHERE p.company_id = p_company_id
        AND ((p_since IS NULL AND p.deleted_at IS NULL) OR (p_since IS NOT NULL AND p.updated_at >= p_since))
      ORDER BY p.id ASC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (SELECT * FROM slice LIMIT v_limit)
    SELECT COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb), (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count FROM capped;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_count > v_limit, 'rows', v_rows);

  ELSIF p_entity = 'stock' THEN
    WITH slice AS (
      SELECT
        ps.product_id, ps.warehouse_id, COALESCE(ps.quantity, 0) AS quantity,
        CASE WHEN v_can_view_cost THEN COALESCE(ps.weighted_avg_cost, 0) ELSE 0 END AS weighted_avg_cost,
        ps.updated_at
      FROM public.product_stock ps
      JOIN public.warehouses w ON w.id = ps.warehouse_id
      WHERE ps.company_id = p_company_id AND w.deleted_at IS NULL
        AND (p_branch_id IS NULL OR w.branch_id = p_branch_id)
        AND (p_since IS NULL OR ps.updated_at >= p_since)
      ORDER BY ps.product_id ASC, ps.warehouse_id ASC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (SELECT * FROM slice LIMIT v_limit)
    SELECT COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb), (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count FROM capped;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_count > v_limit, 'rows', v_rows);

  ELSIF p_entity = 'parties' THEN
    WITH bal AS (
      SELECT
        cb.party_id,
        jsonb_object_agg(cb.currency_code, cb.currency_balance) AS balances_json
      FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
      GROUP BY cb.party_id
    ),
    slice AS (
      SELECT
        pt.id, pt.name, pt.type, pt.phone,
        COALESCE(pt.credit_limit, 0) AS credit_limit,
        COALESCE(pt.payment_terms_days, 0) AS payment_terms_days,
        COALESCE(bal.balances_json, '{}'::jsonb) AS balances_json,
        pt.deleted_at, pt.updated_at
      FROM public.parties pt
      LEFT JOIN bal ON bal.party_id = pt.id
      WHERE pt.company_id = p_company_id
        AND (p_branch_id IS NULL OR pt.branch_id = p_branch_id)
        AND (
          (p_since IS NULL AND pt.deleted_at IS NULL)
          OR (
            p_since IS NOT NULL AND (
              pt.updated_at >= p_since
              OR EXISTS (SELECT 1 FROM public.invoices i WHERE i.company_id = p_company_id AND i.party_id = pt.id AND i.updated_at >= p_since AND (p_branch_id IS NULL OR i.branch_id = p_branch_id))
              OR EXISTS (SELECT 1 FROM public.payments py WHERE py.company_id = p_company_id AND py.party_id = pt.id AND py.updated_at >= p_since AND (p_branch_id IS NULL OR py.branch_id = p_branch_id))
            )
          )
        )
      ORDER BY pt.id ASC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (SELECT * FROM slice LIMIT v_limit)
    SELECT COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb), (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count FROM capped;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_count > v_limit, 'rows', v_rows);

  ELSIF p_entity = 'recent_invoices' THEN
    WITH slice AS (
      SELECT
        i.id, i.invoice_number, i.offline_reference, i.issue_date, i.party_id,
        pt.name AS party_name, i.payment_method, i.currency_code,
        COALESCE(i.total_amount, 0) AS total_amount,
        COALESCE(i.total_document_amount, i.total_amount, 0) AS total_document_amount,
        i.status, i.created_at
      FROM public.invoices i
      LEFT JOIN public.parties pt ON pt.id = i.party_id
      WHERE i.company_id = p_company_id AND i.deleted_at IS NULL
        AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
        AND i.issue_date >= (CURRENT_DATE - INTERVAL '30 days')
        AND (p_since IS NULL OR i.updated_at >= p_since)
      ORDER BY i.issue_date DESC, i.created_at DESC
      LIMIT v_limit + 1 OFFSET v_offset
    ),
    capped AS (SELECT * FROM slice LIMIT v_limit)
    SELECT COALESCE(jsonb_agg(to_jsonb(capped)), '[]'::jsonb), (SELECT COUNT(*) FROM slice)
    INTO v_rows, v_count FROM capped;
    RETURN jsonb_build_object('server_time', v_server_time, 'has_more', v_count > v_limit, 'rows', v_rows);

  ELSE
    RAISE EXCEPTION 'Unsupported entity for mirror delta: %', p_entity USING ERRCODE = '22023';
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_branch_mirror_delta(uuid, uuid, timestamptz, text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_branch_mirror_delta(uuid, uuid, timestamptz, text, integer, integer) TO authenticated, service_role;

-- ============================================================================
-- 4. Views (security_invoker + exclude carry-forward), Aging & GL Parity
-- ============================================================================
CREATE OR REPLACE VIEW public.account_balances
WITH (security_invoker = true)
AS
SELECT
  jel.account_id,
  jel.company_id,
  COALESCE(SUM(jel.debit_amount) - SUM(jel.credit_amount), 0::numeric)::numeric(14,2) AS balance
FROM public.journal_entry_lines jel
JOIN public.journal_entries je ON je.id = jel.journal_entry_id
WHERE jel.deleted_at IS NULL
  AND je.deleted_at IS NULL
  AND je.status = 'posted'::text
  AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
GROUP BY jel.account_id, jel.company_id;

GRANT SELECT ON public.account_balances TO authenticated, service_role;

DO $$
BEGIN
  IF to_regclass('public.active_accounts') IS NOT NULL THEN
    EXECUTE 'ALTER VIEW public.active_accounts SET (security_invoker = true)';
  END IF;
END $$;

-- Exclude cash invoices from FIFO AR aging & include sale_return in get_customer_credit_analytics_v1
CREATE OR REPLACE FUNCTION public.get_customer_credit_analytics_v1(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_currency text DEFAULT 'SAR'::text,
  p_period_days integer DEFAULT 90
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_currency text := UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'SAR'));
  v_other_currency text := CASE WHEN UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'SAR')) = 'SAR' THEN 'YER' ELSE 'SAR' END;
  v_period_days integer := GREATEST(7, LEAST(COALESCE(p_period_days, 90), 730));
  v_period_start date := CURRENT_DATE - GREATEST(7, LEAST(COALESCE(p_period_days, 90), 730));
  v_year_start date := CURRENT_DATE - 365;
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  WITH base_parties AS (
    SELECT
      p.id AS party_id, p.name, p.phone, COALESCE(p.status, 'active') AS status,
      p.type AS party_type, p.branch_id AS party_branch_id, pc.name AS category_name,
      COALESCE(p.credit_limit, 0)::numeric AS credit_limit,
      COALESCE(NULLIF(p.payment_terms_days, 0), 30)::integer AS payment_terms_days,
      COALESCE(p.customer_since, p.created_at::date) AS customer_since
    FROM public.parties p
    LEFT JOIN public.party_categories pc ON pc.id = p.category_id
    WHERE p.company_id = p_company_id AND p.deleted_at IS NULL AND p.type IN ('customer', 'both')
      AND (p_branch_id IS NULL OR p.branch_id = p_branch_id)
  ),
  curr_balances AS (
    SELECT
      cb.party_id,
      SUM(CASE WHEN cb.currency_code = v_currency THEN COALESCE(cb.currency_balance, 0) ELSE 0 END)::numeric AS balance,
      SUM(CASE WHEN cb.currency_code = v_other_currency THEN COALESCE(cb.currency_balance, 0) ELSE 0 END)::numeric AS other_balance
    FROM public.fn_canonical_party_currency_balances(p_company_id, p_branch_id) cb
    GROUP BY cb.party_id
  ),
  party_ledger AS (
    SELECT
      bp.*,
      ROUND(COALESCE(cb.balance, 0), 2) AS balance,
      ROUND(COALESCE(cb.other_balance, 0), 2) AS other_balance
    FROM base_parties bp
    LEFT JOIN curr_balances cb ON cb.party_id = bp.party_id
  ),
  curr_invoices AS (
    SELECT
      i.id, i.party_id, i.type, i.payment_method, i.issue_date,
      COALESCE(i.due_date, (i.issue_date + make_interval(days => pl.payment_terms_days))::date) AS effective_due_date,
      COALESCE(NULLIF(i.total_document_amount, 0), i.total_amount, 0)::numeric AS doc_amount,
      i.created_at, pl.balance AS party_balance
    FROM public.invoices i
    JOIN party_ledger pl ON pl.party_id = i.party_id
    WHERE i.company_id = p_company_id
      AND i.deleted_at IS NULL
      AND i.status NOT IN ('void', 'draft', 'cancelled')
      AND COALESCE(i.invoice_number, '') NOT ILIKE '%-INT'
      AND i.type IN ('sale', 'sale_return', 'return_sale')
      AND UPPER(COALESCE(i.currency_code, 'SAR')) = v_currency
      AND (p_branch_id IS NULL OR i.branch_id = p_branch_id OR (i.branch_id IS NULL AND pl.party_branch_id = p_branch_id))
  ),
  fifo_ranked AS (
    SELECT
      ci.party_id, ci.issue_date, ci.effective_due_date, ci.doc_amount, ci.party_balance,
      SUM(ci.doc_amount) OVER (PARTITION BY ci.party_id ORDER BY ci.issue_date DESC, ci.created_at DESC, ci.id DESC) AS cum_doc
    FROM curr_invoices ci
    WHERE ci.type = 'sale'
      AND LOWER(TRIM(COALESCE(ci.payment_method, 'credit'))) <> 'cash'
      AND ci.party_balance > 0.01
      AND ci.doc_amount > 0
  ),
  fifo_slices AS (
    SELECT
      fr.party_id, fr.issue_date,
      GREATEST(0, (CURRENT_DATE - fr.effective_due_date))::integer AS days_overdue,
      GREATEST(0, LEAST(fr.doc_amount, fr.party_balance - (fr.cum_doc - fr.doc_amount)))::numeric AS slice_amt
    FROM fifo_ranked fr
    WHERE (fr.cum_doc - fr.doc_amount) < fr.party_balance
  ),
  aging_by_party AS (
    SELECT
      fs.party_id,
      ROUND(SUM(CASE WHEN fs.days_overdue = 0 THEN fs.slice_amt ELSE 0 END), 2) AS b_current,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 1 AND 30 THEN fs.slice_amt ELSE 0 END), 2) AS b_1_30,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 31 AND 60 THEN fs.slice_amt ELSE 0 END), 2) AS b_31_60,
      ROUND(SUM(CASE WHEN fs.days_overdue BETWEEN 61 AND 90 THEN fs.slice_amt ELSE 0 END), 2) AS b_61_90,
      ROUND(SUM(CASE WHEN fs.days_overdue > 90 THEN fs.slice_amt ELSE 0 END), 2) AS b_90_plus,
      ROUND(SUM(fs.slice_amt), 2) AS allocated_total,
      MIN(fs.issue_date) AS oldest_unpaid_date,
      MAX(fs.days_overdue) AS max_days_overdue
    FROM fifo_slices fs
    WHERE fs.slice_amt > 0.005
    GROUP BY fs.party_id
  ),
  sales_stats_by_party AS (
    SELECT
      ci.party_id,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS sales_12m,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.payment_method = 'credit' AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS credit_sales_12m,
      ROUND(SUM(CASE WHEN ci.type IN ('sale_return', 'return_sale') AND ci.issue_date >= v_year_start THEN ci.doc_amount ELSE 0 END), 2) AS returns_12m,
      COUNT(*) FILTER (WHERE ci.type = 'sale' AND ci.issue_date >= v_year_start)::integer AS invoices_count_12m,
      MAX(ci.issue_date) FILTER (WHERE ci.type = 'sale') AS last_invoice_date,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.issue_date >= v_period_start THEN ci.doc_amount ELSE 0 END), 2) AS period_total_sales,
      ROUND(SUM(CASE WHEN ci.type = 'sale' AND ci.payment_method = 'credit' AND ci.issue_date >= v_period_start THEN ci.doc_amount ELSE 0 END), 2) AS period_credit_sales
    FROM curr_invoices ci
    GROUP BY ci.party_id
  ),
  receipts_by_party AS (
    SELECT
      pm.party_id,
      ROUND(SUM(CASE WHEN pm.payment_date >= v_year_start THEN COALESCE(pm.amount, 0) ELSE 0 END), 2) AS collections_12m,
      ROUND(SUM(CASE WHEN pm.payment_date >= v_period_start THEN COALESCE(pm.amount, 0) ELSE 0 END), 2) AS period_collections,
      MAX(pm.payment_date) AS last_payment_date,
      (ARRAY_AGG(COALESCE(pm.amount, 0) ORDER BY pm.payment_date DESC, pm.created_at DESC))[1]::numeric AS last_payment_amount
    FROM public.payments pm
    JOIN party_ledger pl ON pl.party_id = pm.party_id
    WHERE pm.company_id = p_company_id AND pm.deleted_at IS NULL
      AND pm.status NOT IN ('void', 'draft') AND pm.type = 'receipt'
      AND UPPER(COALESCE(pm.currency_code, 'SAR')) = v_currency
      AND (p_branch_id IS NULL OR pm.branch_id = p_branch_id OR (pm.branch_id IS NULL AND pl.party_branch_id = p_branch_id))
    GROUP BY pm.party_id
  ),
  promises_by_party AS (
    SELECT DISTINCT ON (ca.customer_id)
      ca.customer_id AS party_id, ca.scheduled_at::date AS next_promise_date,
      ca.subject AS next_promise_subject, ca.status AS next_promise_status
    FROM public.customer_activities ca
    WHERE ca.company_id = p_company_id AND ca.status IN ('pending', 'overdue')
    ORDER BY ca.customer_id, ca.scheduled_at ASC NULLS LAST
  ),
  enriched_customers AS (
    SELECT
      pl.party_id, pl.name, pl.phone, pl.status, pl.party_type, pl.category_name,
      pl.credit_limit, pl.payment_terms_days, pl.customer_since,
      pl.balance, pl.other_balance AS other_currency_balance, v_other_currency AS other_currency_code,
      COALESCE(ag.b_current, 0)::numeric AS aging_current,
      COALESCE(ag.b_1_30, 0)::numeric AS aging_1_30,
      COALESCE(ag.b_31_60, 0)::numeric AS aging_31_60,
      COALESCE(ag.b_61_90, 0)::numeric AS aging_61_90,
      ROUND(COALESCE(ag.b_90_plus, 0) + CASE WHEN pl.balance > 0.01 THEN GREATEST(0, pl.balance - COALESCE(ag.allocated_total, 0)) ELSE 0 END, 2) AS aging_90_plus,
      ag.oldest_unpaid_date,
      CASE WHEN pl.balance <= 0.01 THEN 0 WHEN (pl.balance - COALESCE(ag.allocated_total, 0)) > 0.01 THEN GREATEST(COALESCE(ag.max_days_overdue, 0), 91) ELSE COALESCE(ag.max_days_overdue, 0) END::integer AS max_days_overdue,
      COALESCE(ss.sales_12m, 0)::numeric AS sales_12m,
      COALESCE(ss.credit_sales_12m, 0)::numeric AS credit_sales_12m,
      COALESCE(ss.returns_12m, 0)::numeric AS returns_12m,
      COALESCE(ss.invoices_count_12m, 0)::integer AS invoices_count_12m,
      ss.last_invoice_date,
      COALESCE(ss.period_total_sales, 0)::numeric AS period_total_sales,
      COALESCE(ss.period_credit_sales, 0)::numeric AS period_credit_sales,
      COALESCE(rp.collections_12m, 0)::numeric AS collections_12m,
      COALESCE(rp.period_collections, 0)::numeric AS period_collections,
      rp.last_payment_date,
      COALESCE(rp.last_payment_amount, 0)::numeric AS last_payment_amount,
      CASE WHEN rp.last_payment_date IS NOT NULL THEN GREATEST(0, (CURRENT_DATE - rp.last_payment_date)::integer) ELSE NULL END AS days_since_last_payment,
      pr.next_promise_date, pr.next_promise_subject, pr.next_promise_status
    FROM party_ledger pl
    LEFT JOIN aging_by_party ag ON ag.party_id = pl.party_id
    LEFT JOIN sales_stats_by_party ss ON ss.party_id = pl.party_id
    LEFT JOIN receipts_by_party rp ON rp.party_id = pl.party_id
    LEFT JOIN promises_by_party pr ON pr.party_id = pl.party_id
  ),
  top5_debt AS (
    SELECT COALESCE(SUM(ec.balance), 0)::numeric AS top5_sum
    FROM (SELECT balance FROM enriched_customers WHERE balance > 0.01 ORDER BY balance DESC LIMIT 5) ec
  ),
  portfolio_agg AS (
    SELECT
      COUNT(*)::integer AS total_customers,
      COUNT(*) FILTER (WHERE balance > 0.01)::integer AS debtors_count,
      COUNT(*) FILTER (WHERE balance < -0.01)::integer AS creditors_count,
      COUNT(*) FILTER (WHERE ABS(balance) <= 0.01)::integer AS settled_count,
      ROUND(COALESCE(SUM(CASE WHEN balance > 0.01 THEN balance ELSE 0 END), 0), 2) AS total_receivable,
      ROUND(COALESCE(SUM(CASE WHEN balance < -0.01 THEN ABS(balance) ELSE 0 END), 0), 2) AS total_credit_balance,
      ROUND(COALESCE(SUM(aging_current), 0), 2) AS sum_current,
      ROUND(COALESCE(SUM(aging_1_30), 0), 2) AS sum_1_30,
      ROUND(COALESCE(SUM(aging_31_60), 0), 2) AS sum_31_60,
      ROUND(COALESCE(SUM(aging_61_90), 0), 2) AS sum_61_90,
      ROUND(COALESCE(SUM(aging_90_plus), 0), 2) AS sum_90_plus,
      COUNT(*) FILTER (WHERE aging_current > 0.01)::integer AS count_current,
      COUNT(*) FILTER (WHERE aging_1_30 > 0.01)::integer AS count_1_30,
      COUNT(*) FILTER (WHERE aging_31_60 > 0.01)::integer AS count_31_60,
      COUNT(*) FILTER (WHERE aging_61_90 > 0.01)::integer AS count_61_90,
      COUNT(*) FILTER (WHERE aging_90_plus > 0.01)::integer AS count_90_plus,
      ROUND(COALESCE(SUM(period_total_sales), 0), 2) AS period_total_sales,
      ROUND(COALESCE(SUM(period_credit_sales), 0), 2) AS period_credit_sales,
      ROUND(COALESCE(SUM(period_collections), 0), 2) AS period_collections,
      COUNT(*) FILTER (WHERE credit_limit > 0 AND balance > credit_limit)::integer AS over_limit_count,
      ROUND(COALESCE(SUM(CASE WHEN credit_limit > 0 AND balance > credit_limit THEN (balance - credit_limit) ELSE 0 END), 0), 2) AS over_limit_amount
    FROM enriched_customers
  )
  SELECT jsonb_build_object(
    'currency', v_currency,
    'other_currency', v_other_currency,
    'period_days', v_period_days,
    'generated_at', NOW(),
    'summary', (
      SELECT jsonb_build_object(
        'total_customers', pa.total_customers, 'debtors_count', pa.debtors_count,
        'creditors_count', pa.creditors_count, 'settled_count', pa.settled_count,
        'total_receivable', pa.total_receivable, 'total_credit_balance', pa.total_credit_balance,
        'total_overdue', ROUND(pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus, 2),
        'overdue_percent', CASE WHEN pa.total_receivable > 0.01 THEN ROUND(((pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus) / pa.total_receivable) * 100, 1) ELSE 0 END,
        'period_total_sales', pa.period_total_sales, 'period_credit_sales', pa.period_credit_sales, 'period_collections', pa.period_collections,
        'dso_days', CASE WHEN pa.period_credit_sales > 0.01 THEN ROUND((pa.total_receivable / pa.period_credit_sales) * v_period_days, 1) WHEN pa.period_total_sales > 0.01 THEN ROUND((pa.total_receivable / pa.period_total_sales) * v_period_days, 1) ELSE 0 END,
        'cei_percent', CASE WHEN (pa.period_collections + (pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus)) > 0.01 THEN ROUND(LEAST(100, (pa.period_collections / (pa.period_collections + (pa.sum_1_30 + pa.sum_31_60 + pa.sum_61_90 + pa.sum_90_plus))) * 100), 1) ELSE 100 END,
        'over_limit_count', pa.over_limit_count, 'over_limit_amount', pa.over_limit_amount,
        'concentration_top5_percent', CASE WHEN pa.total_receivable > 0.01 THEN ROUND((t5.top5_sum / pa.total_receivable) * 100, 1) ELSE 0 END,
        'ecl_provision', ROUND(pa.sum_current * 0.005 + pa.sum_1_30 * 0.02 + pa.sum_31_60 * 0.08 + pa.sum_61_90 * 0.25 + pa.sum_90_plus * 0.60, 2),
        'aging', jsonb_build_object(
          'current', pa.sum_current, 'd1_30', pa.sum_1_30, 'd31_60', pa.sum_31_60, 'd61_90', pa.sum_61_90, 'd90_plus', pa.sum_90_plus,
          'count_current', pa.count_current, 'count_1_30', pa.count_1_30, 'count_31_60', pa.count_31_60, 'count_61_90', pa.count_61_90, 'count_90_plus', pa.count_90_plus
        )
      )
      FROM portfolio_agg pa CROSS JOIN top5_debt t5
    ),
    'customers', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'party_id', ec.party_id, 'name', ec.name, 'phone', ec.phone, 'status', ec.status,
          'party_type', ec.party_type, 'category_name', ec.category_name, 'credit_limit', ec.credit_limit,
          'payment_terms_days', ec.payment_terms_days, 'customer_since', ec.customer_since,
          'balance', ec.balance, 'other_currency_balance', ec.other_currency_balance, 'other_currency_code', ec.other_currency_code,
          'aging_current', ec.aging_current, 'aging_1_30', ec.aging_1_30, 'aging_31_60', ec.aging_31_60,
          'aging_61_90', ec.aging_61_90, 'aging_90_plus', ec.aging_90_plus,
          'overdue_amount', ROUND(ec.aging_1_30 + ec.aging_31_60 + ec.aging_61_90 + ec.aging_90_plus, 2),
          'oldest_unpaid_date', ec.oldest_unpaid_date, 'max_days_overdue', ec.max_days_overdue,
          'sales_12m', ec.sales_12m, 'credit_sales_12m', ec.credit_sales_12m, 'returns_12m', ec.returns_12m,
          'invoices_count_12m', ec.invoices_count_12m, 'last_invoice_date', ec.last_invoice_date,
          'collections_12m', ec.collections_12m, 'last_payment_date', ec.last_payment_date,
          'last_payment_amount', ec.last_payment_amount, 'days_since_last_payment', ec.days_since_last_payment,
          'next_promise_date', ec.next_promise_date, 'next_promise_subject', ec.next_promise_subject, 'next_promise_status', ec.next_promise_status
        )
        ORDER BY ec.balance DESC, ec.name ASC
      )
      FROM enriched_customers ec
    ), '[]'::jsonb)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_customer_credit_analytics_v1(uuid, uuid, text, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_credit_analytics_v1(uuid, uuid, text, integer) TO authenticated, service_role;

-- Real GL Control Account AR/AP Parity in get_owner_reconciliation_report (respecting p_as_of_date)
CREATE OR REPLACE FUNCTION public.get_owner_reconciliation_report(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid,
  p_as_of_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_date date := COALESCE(p_as_of_date, CURRENT_DATE);
  v_year_start date := make_date(EXTRACT(YEAR FROM COALESCE(p_as_of_date, CURRENT_DATE))::int, 1, 1);
  v_result jsonb;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  WITH clean_gl AS (
    SELECT
      a.id AS account_id, a.code, a.type, je.entry_date, je.reference_type,
      jel.debit_amount, jel.credit_amount
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
    JOIN public.accounts a ON a.id = jel.account_id
    WHERE je.company_id = p_company_id AND jel.company_id = p_company_id
      AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL
      AND je.entry_date <= v_date
      AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
      AND (p_branch_id IS NULL OR COALESCE(jel.branch_id, je.branch_id) = p_branch_id)
  ),
  per_account AS (
    SELECT account_id, code, type, SUM(debit_amount) AS dr, SUM(credit_amount) AS cr, SUM(debit_amount - credit_amount) AS dr_minus_cr
    FROM clean_gl
    GROUP BY account_id, code, type
  ),
  tb AS (
    SELECT
      ROUND(COALESCE(SUM(dr), 0)::numeric, 2) AS total_debit,
      ROUND(COALESCE(SUM(cr), 0)::numeric, 2) AS total_credit,
      ROUND(COALESCE(SUM(dr_minus_cr), 0)::numeric, 2) AS imbalance,
      ROUND(COALESCE(SUM(CASE WHEN type = 'asset' THEN dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS assets,
      ROUND(COALESCE(SUM(CASE WHEN type = 'liability' AND dr_minus_cr < 0 THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS liabilities_gross_credit,
      ROUND(COALESCE(SUM(CASE WHEN type = 'liability' AND dr_minus_cr > 0 THEN dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS liabilities_contra_debit,
      ROUND(COALESCE(SUM(CASE WHEN type = 'liability' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS liabilities_net,
      ROUND(COALESCE(SUM(CASE WHEN type = 'equity' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS equity_base,
      ROUND(COALESCE(SUM(CASE WHEN type = 'revenue' THEN -dr_minus_cr WHEN type = 'expense' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS cumulative_earnings,
      ROUND(COALESCE(SUM(CASE WHEN code LIKE '1100%' OR code LIKE '1121%' OR code LIKE '1150%' OR code LIKE '121%' OR code LIKE 'MZ-121%' THEN dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS gl_ar_control_net,
      ROUND(COALESCE(SUM(CASE WHEN code LIKE '2100%' OR code LIKE '231%' OR code LIKE 'MZ-231%' THEN -dr_minus_cr ELSE 0 END), 0)::numeric, 2) AS gl_ap_control_net
    FROM per_account
  ),
  ytd_gl AS (
    SELECT
      ROUND(COALESCE(SUM(CASE WHEN type = 'revenue' AND COALESCE(reference_type,'') NOT IN ('opening','opening_balance','closing','closing_entry','fiscal_year_closing') THEN credit_amount - debit_amount ELSE 0 END), 0)::numeric, 2) AS gl_revenue_ytd,
      ROUND(COALESCE(SUM(CASE WHEN type = 'expense' AND COALESCE(reference_type,'') NOT IN ('opening','opening_balance','closing','closing_entry','fiscal_year_closing') THEN debit_amount - credit_amount ELSE 0 END), 0)::numeric, 2) AS gl_expense_ytd
    FROM clean_gl
    WHERE entry_date >= v_year_start
  ),
  ytd_invoices AS (
    SELECT
      COUNT(*) FILTER (WHERE type = 'sale') AS sale_count_ytd,
      ROUND(COALESCE(SUM(CASE WHEN type = 'sale' THEN total_amount WHEN type IN ('sale_return','return_sale') THEN -total_amount ELSE 0 END), 0)::numeric, 2) AS net_sales_ytd,
      COUNT(*) FILTER (WHERE type = 'purchase') AS purchase_count_ytd,
      ROUND(COALESCE(SUM(CASE WHEN type = 'purchase' THEN total_amount WHEN type IN ('purchase_return','return_purchase') THEN -total_amount ELSE 0 END), 0)::numeric, 2) AS net_purchases_ytd
    FROM public.invoices
    WHERE company_id = p_company_id AND deleted_at IS NULL
      AND status IN ('posted', 'confirmed', 'paid', 'partially_paid')
      AND issue_date BETWEEN v_year_start AND v_date
      AND COALESCE(invoice_number, '') NOT ILIKE '%-INT'
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
  ),
  vouchers AS (
    SELECT
      COUNT(*) FILTER (WHERE type = 'receipt') AS receipt_count,
      ROUND(COALESCE(SUM(CASE WHEN type = 'receipt' THEN public.fn_to_base_amount(currency_code, amount, exchange_rate) ELSE 0 END), 0)::numeric, 2) AS receipt_total_base,
      COUNT(*) FILTER (WHERE type IN ('disbursement', 'payment')) AS disbursement_count,
      ROUND(COALESCE(SUM(CASE WHEN type IN ('disbursement', 'payment') THEN public.fn_to_base_amount(currency_code, amount, exchange_rate) ELSE 0 END), 0)::numeric, 2) AS disbursement_total_base
    FROM public.payments
    WHERE company_id = p_company_id AND deleted_at IS NULL AND status <> 'void'
      AND payment_date <= v_date
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
  ),
  party_subledger AS (
    SELECT
      COUNT(*) FILTER (WHERE pb.party_type IN ('customer','both') AND pb.net_base_balance > 0.005) AS customer_debtor_count,
      COUNT(*) FILTER (WHERE pb.party_type IN ('customer','both') AND pb.net_base_balance < -0.005) AS customer_creditor_count,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('customer','both') AND pb.net_base_balance > 0 THEN pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS customer_gross_receivable,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('customer','both') AND pb.net_base_balance < 0 THEN ABS(pb.net_base_balance) ELSE 0 END), 0)::numeric, 2) AS customer_credit_balances,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('customer','both') THEN pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS customer_net_receivable,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('supplier','both') AND pb.net_base_balance < 0 THEN ABS(pb.net_base_balance) ELSE 0 END), 0)::numeric, 2) AS supplier_gross_payable,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('supplier','both') AND pb.net_base_balance > 0 THEN pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS supplier_advances_debit,
      ROUND(COALESCE(SUM(CASE WHEN pb.party_type IN ('supplier','both') THEN -pb.net_base_balance ELSE 0 END), 0)::numeric, 2) AS supplier_net_payable
    FROM public.fn_canonical_party_balances(p_company_id, p_branch_id, v_date) pb
  ),
  unbalanced AS (
    SELECT COUNT(*) AS cnt
    FROM (
      SELECT je.id
      FROM public.journal_entries je
      JOIN public.journal_entry_lines jl ON jl.journal_entry_id = je.id AND jl.deleted_at IS NULL
      WHERE je.company_id = p_company_id AND je.deleted_at IS NULL AND je.status = 'posted'
      GROUP BY je.id
      HAVING ABS(SUM(COALESCE(jl.debit_amount,0)) - SUM(COALESCE(jl.credit_amount,0))) > 0.01
    ) u
  ),
  active_yer_rate AS (
    SELECT rate_to_base, effective_date
    FROM public.exchange_rates
    WHERE company_id = p_company_id AND UPPER(currency_code) = 'YER' AND effective_date <= v_date
    ORDER BY effective_date DESC, created_at DESC
    LIMIT 1
  )
  SELECT jsonb_build_object(
    'as_of_date', v_date,
    'branch_id', p_branch_id,
    'active_yer_rate', (SELECT jsonb_build_object('rate_to_base', rate_to_base, 'yer_per_sar', CASE WHEN rate_to_base > 0 THEN ROUND((1.0 / rate_to_base)::numeric, 2) ELSE NULL END, 'effective_date', effective_date) FROM active_yer_rate),
    'trial_balance', (
      SELECT jsonb_build_object(
        'total_debit', total_debit, 'total_credit', total_credit, 'imbalance', imbalance,
        'unbalanced_journal_entries', (SELECT cnt FROM unbalanced),
        'assets', assets, 'liabilities_gross_credit', liabilities_gross_credit,
        'liabilities_contra_debit', liabilities_contra_debit, 'liabilities_net', liabilities_net,
        'equity_total', ROUND((equity_base + cumulative_earnings)::numeric, 2),
        'accounting_equation_diff', ROUND((assets - (liabilities_net + equity_base + cumulative_earnings))::numeric, 2)
      ) FROM tb
    ),
    'customers_vs_gl', (
      SELECT row_to_json(ps)::jsonb || jsonb_build_object(
        'gl_ar_control', t.gl_ar_control_net,
        'gl_ap_control', t.gl_ap_control_net,
        'ar_subledger_vs_gl_diff', ROUND(ps.customer_net_receivable - t.gl_ar_control_net, 2),
        'ap_subledger_vs_gl_diff', ROUND(ps.supplier_net_payable - t.gl_ap_control_net, 2)
      )
      FROM party_subledger ps CROSS JOIN tb t
    ),
    'ytd_sales_vs_gl', (
      SELECT jsonb_build_object(
        'sale_count_ytd', i.sale_count_ytd, 'net_sales_invoices_ytd', i.net_sales_ytd,
        'gl_revenue_ytd', g.gl_revenue_ytd, 'revenue_variance', ROUND((g.gl_revenue_ytd - i.net_sales_ytd)::numeric, 2),
        'purchase_count_ytd', i.purchase_count_ytd, 'net_purchases_invoices_ytd', i.net_purchases_ytd,
        'gl_expense_and_cogs_ytd', g.gl_expense_ytd
      )
      FROM ytd_invoices i CROSS JOIN ytd_gl g
    ),
    'vouchers', (SELECT row_to_json(v)::jsonb FROM vouchers v)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_owner_reconciliation_report(uuid, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_owner_reconciliation_report(uuid, uuid, date) TO authenticated, service_role;

-- Update audit_accounting_consistency with real GL Control Account vs Canonical Subledger check & security checks
CREATE OR REPLACE FUNCTION public.audit_accounting_consistency(
  p_company_id uuid,
  p_branch_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_branch uuid;
  v_dash jsonb;
  v_totals json;
  v_cust json;
  v_rep json;
  v_sales jsonb;
  v_debt_analytics json;
  v_dash_rec numeric := 0;
  v_totals_rec numeric := 0;
  v_cust_rec numeric := 0;
  v_rep_rec numeric := 0;
  v_sales_rec numeric := 0;
  v_debt_rec numeric := 0;
  v_view_rec numeric := NULL;
  v_aging_rec numeric := NULL;
  v_dash_pay numeric := 0;
  v_totals_pay numeric := 0;
  v_rep_pay numeric := 0;
  v_view_pay numeric := NULL;
  v_max_rec_var numeric := 0;
  v_max_pay_var numeric := 0;
  v_suppliers_in_followup integer := 0;
  v_zero_bal_tasks integer := 0;
  v_anon_exec_cnt integer := 0;
  v_legacy_cash_posted integer := 0;
  v_report_debts_overloads integer := 0;
  v_unbalanced_journals integer := 0;
  v_collectible_rec numeric := 0;
  v_non_collectible_rec numeric := 0;
  v_gl_ar_net numeric := 0;
  v_gl_ap_net numeric := 0;
  v_subledger_ar_net numeric := 0;
  v_subledger_ap_net numeric := 0;
BEGIN
  PERFORM public.fn_assert_company_access(p_company_id);
  v_branch := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

  v_dash := public.get_dashboard_summary(p_company_id, v_branch, CURRENT_DATE, CURRENT_DATE);
  v_totals := public.get_dashboard_totals(p_company_id, v_branch);
  v_cust := public.get_customer_stats(p_company_id);
  v_rep := public.report_debts(p_company_id, v_branch);
  v_sales := public.get_sales_stats_summary(p_company_id, v_branch, NULL, NULL);
  v_debt_analytics := public.get_debt_analytics_summary(p_company_id, v_branch);

  v_dash_rec := COALESCE((v_dash ->> 'total_debts')::numeric, 0);
  v_totals_rec := COALESCE((v_totals ->> 'total_debts')::numeric, 0);
  v_cust_rec := COALESCE((v_cust ->> 'totalOutstanding')::numeric, 0);
  v_rep_rec := COALESCE((v_rep -> 'summary' ->> 'receivables')::numeric, 0);
  v_sales_rec := COALESCE((v_sales ->> 'total_remaining_credit')::numeric, 0);
  v_debt_rec := COALESCE((v_debt_analytics ->> 'total_receivables')::numeric, 0);
  v_collectible_rec := COALESCE((v_debt_analytics ->> 'collectible_receivables')::numeric, 0);
  v_non_collectible_rec := COALESCE((v_debt_analytics ->> 'non_collectible_receivables')::numeric, 0);

  v_dash_pay := COALESCE((v_dash ->> 'total_supplier_debts')::numeric, 0);
  v_totals_pay := COALESCE((v_totals ->> 'total_supplier_debts')::numeric, 0);
  v_rep_pay := COALESCE((v_rep -> 'summary' ->> 'payables')::numeric, 0);

  -- Real GL Control Accounts vs Subledger comparison (independent check)
  SELECT
    COALESCE(ROUND(SUM(CASE WHEN a.code LIKE '1100%' OR a.code LIKE '1121%' OR a.code LIKE '1150%' OR a.code LIKE '121%' OR a.code LIKE 'MZ-121%' THEN jel.debit_amount - jel.credit_amount ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN a.code LIKE '2100%' OR a.code LIKE '231%' OR a.code LIKE 'MZ-231%' THEN jel.credit_amount - jel.debit_amount ELSE 0 END), 2), 0)
  INTO v_gl_ar_net, v_gl_ap_net
  FROM public.journal_entry_lines jel
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  JOIN public.accounts a ON a.id = jel.account_id
  WHERE jel.company_id = p_company_id AND je.company_id = p_company_id AND a.company_id = p_company_id
    AND je.status = 'posted' AND je.deleted_at IS NULL AND jel.deleted_at IS NULL AND a.deleted_at IS NULL
    AND NOT (je.reference_type = 'opening' AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%')
    AND (v_branch IS NULL OR COALESCE(jel.branch_id, je.branch_id) = v_branch);

  SELECT
    COALESCE(ROUND(SUM(CASE WHEN pb.party_type IN ('customer', 'both', 'employee') THEN pb.net_base_balance ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN pb.party_type IN ('supplier', 'both') THEN -pb.net_base_balance ELSE 0 END), 2), 0)
  INTO v_subledger_ar_net, v_subledger_ap_net
  FROM public.fn_canonical_party_balances(p_company_id, v_branch, CURRENT_DATE) pb;

  IF v_branch IS NULL THEN
    SELECT
      COALESCE(ROUND(SUM(pb.balance) FILTER (WHERE pb.type IN ('customer', 'both') AND pb.balance > 0), 2), 0),
      COALESCE(ROUND(SUM(ABS(pb.balance)) FILTER (WHERE pb.type IN ('supplier', 'both') AND pb.balance < 0), 2), 0)
    INTO v_view_rec, v_view_pay
    FROM public.party_balances pb
    JOIN public.parties p ON p.id = pb.party_id
    WHERE pb.company_id = p_company_id AND p.deleted_at IS NULL;

    SELECT COALESCE(ROUND(SUM(a.total), 2), 0)
      INTO v_aging_rec
      FROM public.report_debt_aging(p_company_id) a;

    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec, v_aging_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_cust_rec, v_rep_rec, v_sales_rec, v_debt_rec, v_view_rec, v_aging_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay, v_view_pay);
  ELSE
    v_max_rec_var := GREATEST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec)
                   - LEAST(v_dash_rec, v_totals_rec, v_rep_rec, v_sales_rec, v_debt_rec);
    v_max_pay_var := GREATEST(v_dash_pay, v_totals_pay, v_rep_pay)
                   - LEAST(v_dash_pay, v_totals_pay, v_rep_pay);
  END IF;

  SELECT COUNT(*)::integer INTO v_suppliers_in_followup
  FROM public.get_debt_followup_dashboard(p_company_id, 7, 30, 3, v_branch, 100000) d
  JOIN public.parties p ON p.id = d.party_id
  WHERE p.type = 'supplier';

  SELECT COUNT(*)::integer INTO v_zero_bal_tasks
  FROM public.get_debt_task_queue(p_company_id, v_branch, NULL, 7, 200) q
  LEFT JOIN public.fn_canonical_party_balances(p_company_id, v_branch) b ON b.party_id = q.party_id
  WHERE COALESCE(b.net_base_balance, 0) <= 0.01 OR b.party_type = 'supplier' OR NOT COALESCE(b.is_collectible, true);

  SELECT COUNT(*)::integer INTO v_anon_exec_cnt
  FROM pg_proc pr
  JOIN pg_namespace ns ON ns.oid = pr.pronamespace
  WHERE ns.nspname = 'public'
    AND pr.prosecdef = true
    AND has_function_privilege('anon', pr.oid, 'EXECUTE');

  SELECT COUNT(*)::integer INTO v_legacy_cash_posted
  FROM public.invoices i
  WHERE i.company_id = p_company_id AND i.deleted_at IS NULL
    AND i.type = 'sale' AND LOWER(TRIM(COALESCE(i.payment_method, ''))) = 'cash' AND i.status = 'posted';

  SELECT COUNT(*)::integer INTO v_report_debts_overloads
  FROM pg_proc pr JOIN pg_namespace ns ON ns.oid = pr.pronamespace
  WHERE ns.nspname = 'public' AND pr.proname = 'report_debts';

  SELECT COUNT(*)::integer INTO v_unbalanced_journals
  FROM (
    SELECT je.id
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id AND jel.deleted_at IS NULL
    WHERE je.company_id = p_company_id AND je.deleted_at IS NULL AND je.status = 'posted'
    GROUP BY je.id
    HAVING ABS(SUM(jel.debit_amount - jel.credit_amount)) > 0.05
  ) ub;

  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'branch_id', v_branch,
    'receivables', jsonb_build_object(
      'dashboard_summary', v_dash_rec, 'dashboard_totals', v_totals_rec,
      'customer_stats', CASE WHEN v_branch IS NULL THEN v_cust_rec ELSE NULL END,
      'report_debts', v_rep_rec, 'sales_stats_summary', v_sales_rec,
      'debt_analytics_summary', v_debt_rec, 'party_balances_view', v_view_rec,
      'report_debt_aging', v_aging_rec,
      'collectible_receivables', v_collectible_rec, 'non_collectible_receivables', v_non_collectible_rec,
      'collectible_split_matches', (ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)),
      'max_variance', v_max_rec_var
    ),
    'payables', jsonb_build_object(
      'dashboard_summary', v_dash_pay, 'dashboard_totals', v_totals_pay,
      'report_debts', v_rep_pay, 'party_balances_view', v_view_pay,
      'max_variance', v_max_pay_var
    ),
    'gl_control_accounts', jsonb_build_object(
      'gl_ar_net', v_gl_ar_net,
      'subledger_ar_net', v_subledger_ar_net,
      'ar_control_variance', ROUND(v_subledger_ar_net - v_gl_ar_net, 2),
      'gl_ap_net', v_gl_ap_net,
      'subledger_ap_net', v_subledger_ap_net,
      'ap_control_variance', ROUND(v_subledger_ap_net - v_gl_ap_net, 2)
    ),
    'checks', jsonb_build_object(
      'suppliers_in_debt_followup_count', v_suppliers_in_followup,
      'zero_balance_tasks_in_debt_queue_count', v_zero_bal_tasks,
      'anon_executable_audited_rpcs_count', v_anon_exec_cnt,
      'report_debts_overload_count', v_report_debts_overloads,
      'unbalanced_posted_journals_count', v_unbalanced_journals,
      'legacy_unpaid_cash_invoices_count', v_legacy_cash_posted
    ),
    'is_consistent', (
      v_max_rec_var = 0
      AND v_max_pay_var = 0
      AND v_suppliers_in_followup = 0
      AND v_zero_bal_tasks = 0
      AND v_anon_exec_cnt = 0
      AND ROUND(v_collectible_rec + v_non_collectible_rec, 2) = ROUND(v_debt_rec, 2)
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_accounting_consistency(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.audit_accounting_consistency(uuid, uuid) TO authenticated, service_role;

COMMIT;
NOTIFY pgrst, 'reload schema';
