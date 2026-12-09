-- ============================================================================
-- Wave 82: Scientific Audit P0/P1 Hardening Migration
-- ============================================================================
-- 1. Security Advisor: Enable RLS on public.product_efa_alt & revoke anon on
--    public.fn_guard_sale_below_cost_price()
-- 2. Zero SQL Overloads: Drop legacy 11-arg public.commit_daily_reconciliation
--    and give 12-arg signature explicit DEFAULT NULL trailing params
-- 3. Accounting Integrity:
--    - Include sale_return & purchase_return in fn_enforce_cash_invoice_settlement
--    - Post balanced GL journal entries in quick_adjust_stock_batch
--    - Lock audit_sessions FOR UPDATE and reverse GL journal entry in reverse_audit_session
-- 4. Inventory Costing & Movement Integrity (IAS 2):
--    - Add 'opening' to trg_update_product_stock
--    - Compute company-wide quantity-weighted average cost for products.cost_price
--      in fn_update_weighted_avg_cost (instead of overwriting with a single warehouse)
-- 5. Branch Isolation Hardening:
--    - Enforce warehouse ownership & fn_assert_branch_access in initialize_product_stock_atomic
--    - Enforce branch authorization & strict state machine in update_interbranch_fulfillment_status
-- 6. Performance:
--    - Fix auth_rls_initplan on interbranch_fulfillment_orders policies
--    - Add targeted indexes for hot foreign keys
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Security Advisor Remediation
-- ----------------------------------------------------------------------------
ALTER TABLE public.product_efa_alt ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS product_efa_alt_super_admin_only ON public.product_efa_alt;
CREATE POLICY product_efa_alt_super_admin_only
  ON public.product_efa_alt
  FOR ALL
  TO authenticated
  USING (public.is_super_admin())
  WITH CHECK (public.is_super_admin());

REVOKE EXECUTE ON FUNCTION public.fn_guard_sale_below_cost_price() FROM anon, PUBLIC;

-- ----------------------------------------------------------------------------
-- 2. Eliminate commit_daily_reconciliation SQL Overload (11-arg vs 12-arg)
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.commit_daily_reconciliation(
  uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text
);

CREATE OR REPLACE FUNCTION public.commit_daily_reconciliation(
  p_company_id uuid,
  p_date date,
  p_branch_id uuid,
  p_opening_float numeric,
  p_actual_cash_counted numeric,
  p_cash_denominations jsonb,
  p_card_terminal_receipt_total numeric,
  p_float_retained_for_tomorrow numeric,
  p_cash_handed_to_owner numeric,
  p_variance_reason text DEFAULT NULL::text,
  p_notes text DEFAULT NULL::text,
  p_cash_rates jsonb DEFAULT NULL::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_user_id uuid;
    v_user_role text;
    v_summary jsonb;
    v_opening_float numeric(19,4);
    v_expected_cash numeric(19,4);
    v_cash_variance numeric(19,4);
    v_expected_card numeric(19,4);
    v_card_variance numeric(19,4);
    v_tolerance numeric(19,4) := 10;
    v_branch_count integer := 0;
    v_reconciliation_id uuid;
    v_existing_locked boolean := false;
    v_base_currency text := 'SAR';
    v_counts jsonb;
    v_counted_server numeric(19,4) := 0;
    v_has_counts boolean := false;
    v_missing_rates text;
    v_actual_cash numeric(19,4) := 0;
    v_count_rates jsonb := '{}'::jsonb;
    v_rate_key text;
    v_rate_value numeric;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'عذراً، يجب تسجيل الدخول أولاً' USING ERRCODE = '42501';
    END IF;

    PERFORM public.verify_company_access(p_company_id);
    p_branch_id := public.fn_resolve_authorized_branch(p_company_id, p_branch_id);

    SELECT ucr.role INTO v_user_role
    FROM public.user_company_roles ucr
    WHERE ucr.user_id = v_user_id AND ucr.company_id = p_company_id
    LIMIT 1;

    IF v_user_role = 'viewer' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية لإقفال يومية الصندوق والمطابقة' USING ERRCODE = '42501';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(p_company_id::text || ':' || COALESCE(p_branch_id::text, 'company-scope') || ':' || p_date::text, 0)
    );

    SELECT COUNT(*)::integer INTO v_branch_count FROM public.branches br WHERE br.company_id = p_company_id;

    IF p_branch_id IS NULL AND v_branch_count > 1 THEN
        RAISE EXCEPTION 'عذراً، يجب تحديد الفرع قبل إقفال اليومية (هذه المنشأة بها % فروع). اختر الفرع ثم أعد المحاولة', v_branch_count
            USING ERRCODE = '22023';
    END IF;

    SELECT dr.id, dr.is_locked INTO v_reconciliation_id, v_existing_locked
    FROM public.daily_reconciliations dr
    WHERE dr.company_id = p_company_id
      AND dr.branch_id IS NOT DISTINCT FROM p_branch_id
      AND dr.reconciliation_date = p_date
      AND dr.shift_number = 1
    LIMIT 1;

    IF v_reconciliation_id IS NOT NULL AND v_existing_locked = true AND v_user_role <> 'owner' THEN
        RAISE EXCEPTION 'عذراً، لا تمتلك صلاحية لتعديل إقفال يومية مقفلة بالفعل. هذا الإجراء مقتصر على المالك فقط'
            USING ERRCODE = '42501';
    END IF;

    v_summary := public.get_daily_drawer_summary(p_company_id, p_date, p_branch_id);

    v_base_currency := COALESCE(v_summary->>'base_currency', 'SAR');
    v_expected_cash := COALESCE((v_summary->>'expected_cash_in_drawer')::numeric, 0);
    v_expected_card := COALESCE((v_summary->>'expected_card_terminal')::numeric, 0);
    v_tolerance := COALESCE((v_summary->>'variance_tolerance')::numeric, 10);
    v_opening_float := COALESCE((v_summary->>'opening_float')::numeric, 0);

    v_count_rates := COALESCE(v_summary->'cash_rates', '{}'::jsonb);
    IF p_cash_rates IS NOT NULL AND jsonb_typeof(p_cash_rates) = 'object' THEN
        FOR v_rate_key, v_rate_value IN
            SELECT UPPER(TRIM(kv.key)), COALESCE(public.fn_safe_numeric(kv.value), 0)
              FROM jsonb_each_text(p_cash_rates) kv
        LOOP
            IF COALESCE(v_count_rates ->> v_rate_key, '') = '' THEN
                v_count_rates := v_count_rates || jsonb_build_object(v_rate_key, v_rate_value);
            END IF;
        END LOOP;
    END IF;
    v_count_rates := COALESCE(v_count_rates, '{}'::jsonb);

    v_counts := public.fn_cash_counts_to_base(p_cash_denominations, v_count_rates, v_base_currency);
    v_has_counts := COALESCE((v_counts->>'has_counts')::boolean, false);
    v_counted_server := COALESCE((v_counts->>'total_base')::numeric, 0);

    SELECT string_agg(value, '، ') INTO v_missing_rates
      FROM jsonb_array_elements_text(COALESCE(v_counts->'missing_rates', '[]'::jsonb));

    IF v_missing_rates IS NOT NULL THEN
        RAISE EXCEPTION 'عذراً، لا يوجد سعر صرف صالح للعملات المعدودة (%): اضبط سعر الصرف قبل اعتماد الإقفال',
            v_missing_rates USING ERRCODE = '22023';
    END IF;

    v_actual_cash := CASE WHEN v_has_counts THEN v_counted_server ELSE COALESCE(p_actual_cash_counted, 0) END;

    IF COALESCE(p_float_retained_for_tomorrow, 0) + COALESCE(p_cash_handed_to_owner, 0) > v_actual_cash + v_tolerance THEN
        RAISE EXCEPTION 'عذراً، توزيع النقد يتجاوز المبلغ المعدود: الفكة (%) + المسلَّم للمالك (%) أكبر من المعدود (%) بعملة %',
            COALESCE(p_float_retained_for_tomorrow, 0), COALESCE(p_cash_handed_to_owner, 0), v_actual_cash, v_base_currency
            USING ERRCODE = '22023';
    END IF;

    v_cash_variance := ROUND(v_actual_cash - v_expected_cash, 4);
    v_card_variance := ROUND(COALESCE(p_card_terminal_receipt_total, 0) - v_expected_card, 4);

    IF ABS(v_cash_variance) > v_tolerance AND COALESCE(NULLIF(TRIM(p_variance_reason), ''), '') = '' THEN
        RAISE EXCEPTION 'عذراً، يجب كتابة سبب (مبرر) فارق الكاش % عندما يتجاوز حد التسامح %',
            v_cash_variance, v_tolerance USING ERRCODE = '22023';
    END IF;

    IF ABS(v_card_variance) > v_tolerance AND COALESCE(NULLIF(TRIM(p_variance_reason), ''), '') = '' THEN
        RAISE EXCEPTION 'عذراً، يجب كتابة سبب (مبرر) فارق الشبكة % عندما يتجاوز حد التسامح %',
            v_card_variance, v_tolerance USING ERRCODE = '22023';
    END IF;

    IF v_reconciliation_id IS NOT NULL THEN
        UPDATE public.daily_reconciliations SET
            opening_float = v_opening_float,
            float_retained_for_tomorrow = COALESCE(p_float_retained_for_tomorrow, 0),
            cash_handed_to_owner = COALESCE(p_cash_handed_to_owner, 0),
            total_sales = COALESCE((v_summary->>'total_sales')::numeric, 0),
            cash_sales = COALESCE((v_summary->>'cash_sales')::numeric, 0),
            card_sales = COALESCE((v_summary->>'card_sales')::numeric, 0),
            transfer_sales = COALESCE((v_summary->>'transfer_sales')::numeric, 0),
            credit_sales = COALESCE((v_summary->>'credit_sales')::numeric, 0),
            returns_cash = COALESCE((v_summary->>'returns_cash')::numeric, 0),
            returns_card = COALESCE((v_summary->>'returns_card')::numeric, 0),
            cash_receipts = COALESCE((v_summary->>'cash_receipts')::numeric, 0),
            cash_disbursements = COALESCE((v_summary->>'cash_disbursements')::numeric, 0),
            petty_expenses_cash = COALESCE((v_summary->>'petty_expenses_cash')::numeric, 0),
            expected_cash_in_drawer = v_expected_cash,
            actual_cash_counted = v_actual_cash,
            cash_denominations = COALESCE(p_cash_denominations, '{}'::jsonb),
            base_currency = v_base_currency,
            cash_count_rates = v_count_rates,
            counted_from_denominations = v_has_counts,
            card_terminal_receipt_total = COALESCE(p_card_terminal_receipt_total, 0),
            cash_variance = v_cash_variance,
            card_variance = v_card_variance,
            variance_reason = p_variance_reason,
            employee_breakdown = COALESCE(v_summary->'employee_breakdown', '[]'::jsonb),
            notes = p_notes,
            closed_by = v_user_id,
            closed_at = now(),
            is_locked = true,
            updated_at = now()
        WHERE id = v_reconciliation_id;
    ELSE
        INSERT INTO public.daily_reconciliations (
            company_id, branch_id, reconciliation_date, shift_number, status,
            opening_float, float_retained_for_tomorrow, cash_handed_to_owner,
            total_sales, cash_sales, card_sales, transfer_sales, credit_sales,
            returns_cash, returns_card, cash_receipts, cash_disbursements, petty_expenses_cash,
            expected_cash_in_drawer, actual_cash_counted, cash_denominations,
            base_currency, cash_count_rates, counted_from_denominations,
            card_terminal_receipt_total, cash_variance, card_variance, variance_reason,
            employee_breakdown, notes, closed_by, closed_at, is_locked
        ) VALUES (
            p_company_id, p_branch_id, p_date, 1, 'closed',
            v_opening_float, COALESCE(p_float_retained_for_tomorrow, 0), COALESCE(p_cash_handed_to_owner, 0),
            COALESCE((v_summary->>'total_sales')::numeric, 0),
            COALESCE((v_summary->>'cash_sales')::numeric, 0),
            COALESCE((v_summary->>'card_sales')::numeric, 0),
            COALESCE((v_summary->>'transfer_sales')::numeric, 0),
            COALESCE((v_summary->>'credit_sales')::numeric, 0),
            COALESCE((v_summary->>'returns_cash')::numeric, 0),
            COALESCE((v_summary->>'returns_card')::numeric, 0),
            COALESCE((v_summary->>'cash_receipts')::numeric, 0),
            COALESCE((v_summary->>'cash_disbursements')::numeric, 0),
            COALESCE((v_summary->>'petty_expenses_cash')::numeric, 0),
            v_expected_cash, v_actual_cash, COALESCE(p_cash_denominations, '{}'::jsonb),
            v_base_currency, v_count_rates, v_has_counts,
            COALESCE(p_card_terminal_receipt_total, 0), v_cash_variance, v_card_variance, p_variance_reason,
            COALESCE(v_summary->'employee_breakdown', '[]'::jsonb), p_notes, v_user_id, now(), true
        ) RETURNING id INTO v_reconciliation_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'reconciliation_id', v_reconciliation_id,
        'base_currency', v_base_currency,
        'cash_rates', v_count_rates,
        'actual_cash_counted', v_actual_cash,
        'counted_from_denominations', v_has_counts,
        'counted_rows', COALESCE(v_counts->'rows', '[]'::jsonb),
        'opening_float', v_opening_float,
        'expected_cash_in_drawer', v_expected_cash,
        'expected_card_terminal', v_expected_card,
        'cash_variance', v_cash_variance,
        'card_variance', v_card_variance,
        'variance_tolerance', v_tolerance,
        'is_within_tolerance', (ABS(v_cash_variance) <= v_tolerance AND ABS(v_card_variance) <= v_tolerance),
        'cash_handed_to_owner', COALESCE(p_cash_handed_to_owner, 0),
        'float_retained_for_tomorrow', COALESCE(p_float_retained_for_tomorrow, 0),
        'message', 'تم إقفال يومية المحل واعتماد المطابقة بنجاح'
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.commit_daily_reconciliation(
  uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commit_daily_reconciliation(
  uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text, jsonb
) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Accounting Integrity: Cash Returns Settlement + Stock Adjustment GL + Audit Reversal GL
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_enforce_cash_invoice_settlement()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF TG_OP = 'UPDATE'
     AND OLD.status = 'paid'
     AND NEW.status = 'paid'
     AND NEW.paid_amount = NEW.total_amount THEN
    RETURN NEW;
  END IF;

  IF NEW.deleted_at IS NULL
     AND NEW.type IN ('sale', 'purchase', 'sale_return', 'purchase_return')
     AND LOWER(TRIM(COALESCE(NEW.payment_method, ''))) = 'cash'
     AND NEW.status IN ('posted', 'confirmed', 'partially_paid', 'paid')
     AND COALESCE(NEW.total_amount, 0) > 0 THEN
    NEW.paid_amount := NEW.total_amount;
    NEW.status := 'paid';
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.quick_adjust_stock_batch(
  p_company_id uuid,
  p_items jsonb,
  p_notes text DEFAULT 'manual_batch_adjustment'::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
    v_user_id        uuid;
    v_company_id     uuid;
    v_item           record;
    v_product        record;
    v_warehouse      record;
    v_current_stock  numeric;
    v_target_qty     numeric;
    v_diff           numeric;
    v_unit_cost      numeric;
    v_line_cost      numeric;
    v_adjusted_count integer := 0;
    v_txn_type       text;
    v_inv_account_id uuid;
    v_adj_account_id uuid;
    v_branch_id      uuid;
    v_journal_id     uuid;
    v_journal_ids    uuid[] := ARRAY[]::uuid[];
    v_branch_net     jsonb := '{}'::jsonb;
    v_branch_key     text;
    v_net_val        numeric;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
    END IF;

    v_company_id := public.verify_company_access(p_company_id);

    IF NOT (public.user_is_admin_or_manager(v_company_id) OR public.has_permission('inventory:adjust', v_company_id)) THEN
        RAISE EXCEPTION 'ليس لديك صلاحية تسوية المخزون' USING ERRCODE = '42501';
    END IF;

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'قائمة أصناف التسوية فارغة' USING ERRCODE = '22023';
    END IF;

    FOR v_item IN
        SELECT
            (x.val->>'product_id')::uuid AS product_id,
            (x.val->>'warehouse_id')::uuid AS warehouse_id,
            (x.val->>'quantity')::numeric AS quantity
        FROM jsonb_array_elements(p_items) AS x(val)
        ORDER BY 1, 2
    LOOP
        IF v_item.product_id IS NULL OR v_item.warehouse_id IS NULL THEN
            RAISE EXCEPTION 'معرف المنتج أو المستودع غير صالح' USING ERRCODE = '22023';
        END IF;

        IF v_item.quantity IS NULL OR v_item.quantity < 0 THEN
            RAISE EXCEPTION 'الكمية المستهدفة يجب أن تكون صفراً أو قيمة موجبة' USING ERRCODE = '22023';
        END IF;

        SELECT id, purchase_price, cost_price INTO v_product
        FROM public.products
        WHERE id = v_item.product_id AND company_id = v_company_id AND deleted_at IS NULL;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'المنتج غير موجود أو لا ينتمي للمنشأة: %', v_item.product_id USING ERRCODE = '22023';
        END IF;

        SELECT id, branch_id INTO v_warehouse
        FROM public.warehouses
        WHERE id = v_item.warehouse_id AND company_id = v_company_id AND deleted_at IS NULL;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'المستودع غير موجود أو لا ينتمي للمنشأة: %', v_item.warehouse_id USING ERRCODE = '22023';
        END IF;

        PERFORM public.fn_assert_branch_access(v_company_id, v_warehouse.branch_id);

        SELECT quantity, weighted_avg_cost INTO v_current_stock, v_unit_cost
        FROM public.product_stock
        WHERE product_id = v_item.product_id AND warehouse_id = v_item.warehouse_id AND company_id = v_company_id
        FOR UPDATE;

        IF NOT FOUND THEN
            v_current_stock := 0;
            v_unit_cost := 0;
        END IF;

        v_unit_cost := COALESCE(NULLIF(v_unit_cost, 0), NULLIF(v_product.cost_price, 0), v_product.purchase_price, 0);
        v_target_qty := v_item.quantity;
        v_diff := v_target_qty - v_current_stock;

        IF v_diff <> 0 THEN
            v_txn_type := CASE WHEN v_diff > 0 THEN 'adj_in' ELSE 'adj_out' END;
            v_line_cost := ROUND(ABS(v_diff) * v_unit_cost, 4);

            INSERT INTO public.inventory_transactions (
                company_id, product_id, warehouse_id, quantity,
                unit_cost, total_cost, transaction_type,
                reference_type, reference_id, created_by
            ) VALUES (
                v_company_id, v_item.product_id, v_item.warehouse_id, ABS(v_diff),
                v_unit_cost, v_line_cost,
                v_txn_type, 'manual_adjustment', NULL, v_user_id
            );

            IF v_line_cost > 0 THEN
                v_branch_key := COALESCE(v_warehouse.branch_id::text, 'none');
                v_net_val := COALESCE((v_branch_net ->> v_branch_key)::numeric, 0)
                           + CASE WHEN v_diff > 0 THEN v_line_cost ELSE -v_line_cost END;
                v_branch_net := jsonb_set(v_branch_net, ARRAY[v_branch_key], to_jsonb(v_net_val), true);
            END IF;

            v_adjusted_count := v_adjusted_count + 1;
        END IF;
    END LOOP;

    -- Post balanced GL adjustment journal per affected branch
    IF v_branch_net <> '{}'::jsonb THEN
        SELECT a.id INTO v_inv_account_id
        FROM public.accounts a
        WHERE a.company_id = v_company_id
          AND a.deleted_at IS NULL
          AND COALESCE(a.allow_posting, true) = true
          AND (a.code = '1200' OR a.code LIKE 'MZ-131%' OR a.code LIKE '131%')
        ORDER BY CASE WHEN a.code = '1200' THEN 0 ELSE 1 END, a.code
        LIMIT 1;

        SELECT a.id INTO v_adj_account_id
        FROM public.accounts a
        WHERE a.company_id = v_company_id
          AND a.deleted_at IS NULL
          AND COALESCE(a.allow_posting, true) = true
          AND (a.code = '5200' OR a.code = '5100' OR a.code LIKE '50%')
        ORDER BY CASE WHEN a.code = '5200' THEN 0 WHEN a.code = '5100' THEN 1 ELSE 2 END, a.code
        LIMIT 1;

        IF v_inv_account_id IS NOT NULL AND v_adj_account_id IS NOT NULL THEN
            PERFORM set_config('app.rpc_authorized', 'true', true);

            FOR v_branch_key, v_net_val IN
                SELECT kv.key, ROUND(kv.value::numeric, 2)
                FROM jsonb_each_text(v_branch_net) kv
            LOOP
                IF ABS(v_net_val) > 0.01 THEN
                    v_branch_id := CASE WHEN v_branch_key = 'none' THEN NULL ELSE v_branch_key::uuid END;

                    INSERT INTO public.journal_entries (
                        company_id, branch_id, entry_date, description,
                        reference_type, reference_id, status, created_by
                    ) VALUES (
                        v_company_id, v_branch_id, CURRENT_DATE,
                        COALESCE(NULLIF(TRIM(p_notes), ''), 'تسوية مخزنية يدوية سريعة'),
                        'manual_adjustment', NULL, 'draft', v_user_id
                    ) RETURNING id INTO v_journal_id;

                    IF v_net_val > 0 THEN
                        INSERT INTO public.journal_entry_lines (
                            journal_entry_id, account_id, debit_amount, credit_amount, description, company_id, branch_id
                        ) VALUES
                            (v_journal_id, v_inv_account_id, v_net_val, 0, 'فائض تسوية مخزنية', v_company_id, v_branch_id),
                            (v_journal_id, v_adj_account_id, 0, v_net_val, 'فائض تسوية مخزنية', v_company_id, v_branch_id);
                    ELSE
                        INSERT INTO public.journal_entry_lines (
                            journal_entry_id, account_id, debit_amount, credit_amount, description, company_id, branch_id
                        ) VALUES
                            (v_journal_id, v_adj_account_id, ABS(v_net_val), 0, 'عجز تسوية مخزنية', v_company_id, v_branch_id),
                            (v_journal_id, v_inv_account_id, 0, ABS(v_net_val), 'عجز تسوية مخزنية', v_company_id, v_branch_id);
                    END IF;

                    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_journal_id;
                    v_journal_ids := array_append(v_journal_ids, v_journal_id);
                END IF;
            END LOOP;
        END IF;
    END IF;

    BEGIN
        PERFORM public.audit_write(
            'stock_batch_adjusted',
            'product_stock',
            NULL,
            v_company_id,
            jsonb_build_object(
                'reason', p_notes,
                'item_count', jsonb_array_length(p_items),
                'adjusted_count', v_adjusted_count,
                'journal_ids', v_journal_ids
            )
        );
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;

    RETURN jsonb_build_object(
        'success', true,
        'company_id', v_company_id,
        'adjusted_count', v_adjusted_count,
        'journal_ids', v_journal_ids
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.reverse_audit_session(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_session RECORD;
  v_item RECORD;
  v_orig_je RECORD;
  v_rev_je_id uuid := NULL;
  v_count int := 0;
BEGIN
  -- Lock audit_sessions row to prevent concurrent double-reversal
  SELECT s.*, w.branch_id AS warehouse_branch_id
  INTO v_session
  FROM public.audit_sessions s
  JOIN public.warehouses w ON w.id = s.warehouse_id AND w.company_id = s.company_id
  WHERE s.id = p_session_id
  FOR UPDATE OF s;

  IF v_session IS NULL THEN
    RAISE EXCEPTION 'audit_session_not_found: %', p_session_id USING ERRCODE = 'P0002';
  END IF;

  PERFORM public.fn_assert_branch_access(v_session.company_id, v_session.warehouse_branch_id);

  IF NOT public.is_super_admin() AND NOT EXISTS (
    SELECT 1 FROM public.user_company_roles ucr
    WHERE ucr.user_id = auth.uid() AND ucr.company_id = v_session.company_id
      AND ucr.role IN ('owner','admin','accountant')
  ) THEN
    RAISE EXCEPTION 'access_denied' USING ERRCODE = '42501';
  END IF;

  IF v_session.status <> 'completed' THEN
    RAISE EXCEPTION 'لا يمكن عكس جلسة جرد غير منجزة (الحالة: %)', v_session.status;
  END IF;

  FOR v_item IN
    SELECT product_id, quantity, transaction_type, unit_cost
    FROM public.inventory_transactions
    WHERE reference_type IN ('stock_audit', 'audit')
      AND reference_id = p_session_id
  LOOP
    PERFORM public.fn_post_inventory_movement(
      v_session.company_id, v_item.product_id, v_session.warehouse_id, v_item.quantity,
      CASE WHEN v_item.transaction_type = 'adj_in' THEN 'adj_out' ELSE 'adj_in' END,
      'audit_reversal', p_session_id, auth.uid(), v_item.unit_cost
    );
    v_count := v_count + 1;
  END LOOP;

  -- Reverse any posted GL journal entry associated with this stock audit session
  FOR v_orig_je IN
    SELECT id, company_id, branch_id, description
    FROM public.journal_entries
    WHERE company_id = v_session.company_id
      AND reference_type = 'stock_audit'
      AND reference_id = p_session_id
      AND status = 'posted'
      AND deleted_at IS NULL
      AND reversed_by_je_id IS NULL
  LOOP
    PERFORM set_config('app.rpc_authorized', 'true', true);

    INSERT INTO public.journal_entries (
      company_id, branch_id, entry_date, description,
      reference_type, reference_id, status, created_by
    ) VALUES (
      v_orig_je.company_id,
      v_orig_je.branch_id,
      CURRENT_DATE,
      'عكس قيد: ' || COALESCE(v_orig_je.description, 'تسوية فروقات الجرد المخزني'),
      'audit_reversal',
      p_session_id,
      'draft',
      auth.uid()
    ) RETURNING id INTO v_rev_je_id;

    INSERT INTO public.journal_entry_lines (
      journal_entry_id, account_id, debit_amount, credit_amount, description, company_id, branch_id, party_id
    )
    SELECT
      v_rev_je_id,
      jel.account_id,
      jel.credit_amount,
      jel.debit_amount,
      'عكس: ' || COALESCE(jel.description, ''),
      jel.company_id,
      jel.branch_id,
      jel.party_id
    FROM public.journal_entry_lines jel
    WHERE jel.journal_entry_id = v_orig_je.id
      AND jel.deleted_at IS NULL;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_rev_je_id;
    UPDATE public.journal_entries SET reversed_by_je_id = v_rev_je_id WHERE id = v_orig_je.id;
  END LOOP;

  UPDATE public.audit_sessions SET status = 'cancelled', updated_at = now() WHERE id = p_session_id;

  RETURN jsonb_build_object(
    'success', true,
    'session_id', p_session_id,
    'movements_reversed', v_count,
    'reversal_journal_id', v_rev_je_id
  );
END;
$function$;

-- ----------------------------------------------------------------------------
-- 4. Inventory Costing (IAS 2) & Movement Trigger Integrity
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.trg_update_product_stock()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_qty_change   numeric;
  v_company_id   uuid;
BEGIN
  SELECT COALESCE(NEW.company_id, p.company_id) INTO v_company_id
  FROM public.products p
  WHERE p.id = NEW.product_id;

  v_qty_change := CASE NEW.transaction_type
    WHEN 'purchase'        THEN  ABS(NEW.quantity)
    WHEN 'sales_return'    THEN  ABS(NEW.quantity)
    WHEN 'transfer_in'     THEN  ABS(NEW.quantity)
    WHEN 'adj_in'          THEN  ABS(NEW.quantity)
    WHEN 'initial'         THEN  ABS(NEW.quantity)
    WHEN 'opening'         THEN  ABS(NEW.quantity)
    WHEN 'sales'           THEN -ABS(NEW.quantity)
    WHEN 'purchase_return' THEN -ABS(NEW.quantity)
    WHEN 'transfer_out'    THEN -ABS(NEW.quantity)
    WHEN 'adj_out'         THEN -ABS(NEW.quantity)
    WHEN 'adj'             THEN  NEW.quantity
    WHEN 'adjustment'      THEN  NEW.quantity
    ELSE 0
  END;

  IF v_qty_change = 0 THEN RETURN NEW; END IF;

  INSERT INTO public.product_stock(product_id, warehouse_id, quantity, company_id, updated_by)
  VALUES (NEW.product_id, NEW.warehouse_id, v_qty_change, v_company_id, NEW.created_by)
  ON CONFLICT (company_id, product_id, warehouse_id)
  DO UPDATE SET
    quantity   = product_stock.quantity + v_qty_change,
    updated_at = now(),
    updated_by = NEW.created_by;

  UPDATE public.products
  SET updated_at = now()
  WHERE id = NEW.product_id;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_update_weighted_avg_cost()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_old_qty numeric;
  v_old_avg numeric;
  v_new_avg numeric;
  v_company_id uuid;
  v_other_qty numeric := 0;
  v_other_val numeric := 0;
  v_company_wac numeric;
BEGIN
  IF new.transaction_type IN ('purchase', 'transfer_in', 'adj_in', 'opening', 'initial')
     AND new.quantity > 0 AND COALESCE(new.unit_cost, 0) > 0 THEN

    v_company_id := COALESCE(new.company_id, (SELECT company_id FROM public.products WHERE id = new.product_id));

    SELECT quantity, weighted_avg_cost INTO v_old_qty, v_old_avg
    FROM public.product_stock
    WHERE company_id = v_company_id
      AND product_id = new.product_id
      AND warehouse_id = new.warehouse_id
    FOR UPDATE;

    IF v_old_qty IS NULL THEN
      v_old_qty := 0;
      v_old_avg := 0;
    END IF;

    IF v_old_qty <= 0 OR (v_old_qty + new.quantity) <= 0 THEN
      v_new_avg := new.unit_cost;
    ELSE
      v_new_avg := round(
        (v_old_qty * coalesce(v_old_avg, 0) + new.quantity * new.unit_cost)
        / (v_old_qty + new.quantity), 4);
    END IF;

    INSERT INTO public.product_stock (
      product_id, warehouse_id, quantity, weighted_avg_cost, company_id, updated_by
    ) VALUES (
      new.product_id, new.warehouse_id, 0, v_new_avg, v_company_id, new.created_by
    )
    ON CONFLICT (company_id, product_id, warehouse_id) DO UPDATE
    SET weighted_avg_cost = EXCLUDED.weighted_avg_cost,
        updated_at = now();

    IF new.transaction_type = 'purchase' THEN
      -- IAS 2 company-wide quantity-weighted average across all positive-stock warehouses
      SELECT
        COALESCE(SUM(GREATEST(ps.quantity, 0)), 0),
        COALESCE(SUM(GREATEST(ps.quantity, 0) * COALESCE(NULLIF(ps.weighted_avg_cost, 0), v_new_avg)), 0)
      INTO v_other_qty, v_other_val
      FROM public.product_stock ps
      WHERE ps.company_id = v_company_id
        AND ps.product_id = new.product_id
        AND ps.warehouse_id <> new.warehouse_id
        AND ps.quantity > 0;

      IF (v_other_qty + GREATEST(v_old_qty, 0) + new.quantity) > 0 THEN
        v_company_wac := round(
          (v_other_val + GREATEST(v_old_qty, 0) * COALESCE(NULLIF(v_old_avg, 0), v_new_avg) + new.quantity * new.unit_cost)
          / (v_other_qty + GREATEST(v_old_qty, 0) + new.quantity),
          4
        );
      ELSE
        v_company_wac := v_new_avg;
      END IF;

      UPDATE public.products
      SET cost_price = v_company_wac,
          purchase_price = new.unit_cost
      WHERE id = new.product_id
        AND company_id = v_company_id;
    END IF;
  END IF;

  RETURN new;
END;
$function$;

-- ----------------------------------------------------------------------------
-- 5. Branch Isolation Hardening in RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.initialize_product_stock_atomic(
  p_company_id uuid,
  p_product_id uuid,
  p_warehouse_id uuid,
  p_quantity numeric,
  p_unit_cost numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_qty numeric := COALESCE(p_quantity, 0);
  v_cost numeric := GREATEST(0, COALESCE(p_unit_cost, 0));
  v_branch_id uuid;
  v_tx_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  PERFORM public.fn_assert_company_access(p_company_id);

  IF v_qty < 0 THEN
    RAISE EXCEPTION 'الكمية الافتتاحية لا يمكن أن تكون سالبة' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.products
    WHERE id = p_product_id AND company_id = p_company_id AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'المنتج غير موجود أو لا ينتمي للمنشأة' USING ERRCODE = '22023';
  END IF;

  SELECT branch_id INTO v_branch_id
  FROM public.warehouses
  WHERE id = p_warehouse_id AND company_id = p_company_id AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'المستودع غير موجود أو لا ينتمي للمنشأة' USING ERRCODE = '22023';
  END IF;

  PERFORM public.fn_assert_branch_access(p_company_id, v_branch_id);

  INSERT INTO public.inventory_transactions (
    company_id, created_by, product_id, warehouse_id,
    quantity, unit_cost, total_cost, transaction_type, reference_type
  ) VALUES (
    p_company_id, v_uid, p_product_id, p_warehouse_id,
    v_qty, v_cost, ROUND(v_qty * v_cost, 4), 'initial', 'opening_balance'
  ) RETURNING id INTO v_tx_id;

  RETURN jsonb_build_object('id', v_tx_id, 'quantity', v_qty, 'total_cost', ROUND(v_qty * v_cost, 4));
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_interbranch_fulfillment_status(
  p_order_id uuid,
  p_status text,
  p_notes text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_order RECORD;
  v_can_access_selling boolean := false;
  v_can_access_fulfilling boolean := false;
BEGIN
  IF p_status NOT IN ('dispatched', 'delivered') THEN
    RAISE EXCEPTION 'حالة التسليم غير صالحة (%)' , p_status USING ERRCODE = '23514';
  END IF;

  SELECT * INTO v_order
  FROM public.interbranch_fulfillment_orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'أمر التسليم البيني غير موجود' USING ERRCODE = 'P0002';
  END IF;

  PERFORM public.fn_assert_company_access(v_order.company_id);

  IF v_order.status = 'cancelled' THEN
    RAISE EXCEPTION 'لا يمكن تحديث أمر تسليم ملغي' USING ERRCODE = '22023';
  END IF;

  IF p_status = 'dispatched' THEN
    IF v_order.status <> 'pending_pickup' THEN
      RAISE EXCEPTION 'لا يمكن تحويل أمر التسليم إلى تم الشحن من الحالة الحالية (%)' , v_order.status USING ERRCODE = '22023';
    END IF;
    PERFORM public.fn_assert_branch_access(v_order.company_id, v_order.fulfilling_branch_id);
  ELSIF p_status = 'delivered' THEN
    IF v_order.status <> 'dispatched' THEN
      RAISE EXCEPTION 'يجب تأكيد الشحن أولاً قبل التسليم (الحالة الحالية: %)' , v_order.status USING ERRCODE = '22023';
    END IF;
    v_can_access_fulfilling := public.fn_has_all_branch_access(v_order.company_id)
      OR (v_order.fulfilling_branch_id IN (SELECT public.get_auth_branches(v_order.company_id)));
    v_can_access_selling := public.fn_has_all_branch_access(v_order.company_id)
      OR (v_order.selling_branch_id IN (SELECT public.get_auth_branches(v_order.company_id)));
    IF NOT (v_can_access_fulfilling OR v_can_access_selling) THEN
      RAISE EXCEPTION 'لا تمتلك صلاحية تحديث أمر التسليم لهذا الفرع' USING ERRCODE = '42501';
    END IF;
  END IF;

  UPDATE public.interbranch_fulfillment_orders
  SET status = p_status,
      dispatched_by = auth.uid(),
      dispatched_at = now(),
      notes = COALESCE(NULLIF(TRIM(p_notes), ''), notes),
      updated_at = now()
  WHERE id = p_order_id;

  RETURN jsonb_build_object('success', true, 'order_id', p_order_id, 'status', p_status);
END;
$function$;

-- ----------------------------------------------------------------------------
-- 6. Performance Advisor: Fix auth_rls_initplan on interbranch_fulfillment_orders
--    and add targeted indexes for hot operational foreign keys
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS ibf_select_company ON public.interbranch_fulfillment_orders;
CREATE POLICY ibf_select_company
  ON public.interbranch_fulfillment_orders
  FOR SELECT
  TO authenticated
  USING (
    (SELECT public.is_super_admin())
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND (
        company_id IN (SELECT public.fn_auth_all_branch_companies())
        OR fulfilling_branch_id IN (SELECT public.fn_auth_allowed_branches())
        OR selling_branch_id IN (SELECT public.fn_auth_allowed_branches())
      )
    )
  );

DROP POLICY IF EXISTS ibf_modify_company ON public.interbranch_fulfillment_orders;
CREATE POLICY ibf_modify_company
  ON public.interbranch_fulfillment_orders
  FOR ALL
  TO authenticated
  USING (
    (SELECT public.is_super_admin())
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND (
        company_id IN (SELECT public.fn_auth_all_branch_companies())
        OR fulfilling_branch_id IN (SELECT public.fn_auth_allowed_branches())
        OR selling_branch_id IN (SELECT public.fn_auth_allowed_branches())
      )
    )
  )
  WITH CHECK (
    (SELECT public.is_super_admin())
    OR (
      company_id IN (SELECT public.get_auth_companies())
      AND (
        company_id IN (SELECT public.fn_auth_all_branch_companies())
        OR fulfilling_branch_id IN (SELECT public.fn_auth_allowed_branches())
        OR selling_branch_id IN (SELECT public.fn_auth_allowed_branches())
      )
    )
  );

CREATE INDEX IF NOT EXISTS idx_invoice_items_company_product
  ON public.invoice_items (company_id, product_id);

CREATE INDEX IF NOT EXISTS idx_invoice_items_source_branch
  ON public.invoice_items (source_branch_id)
  WHERE source_branch_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_invoice_items_source_warehouse
  ON public.invoice_items (source_warehouse_id)
  WHERE source_warehouse_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_journal_entries_reversed_by
  ON public.journal_entries (reversed_by_je_id)
  WHERE reversed_by_je_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_ibf_fulfilling_branch_status
  ON public.interbranch_fulfillment_orders (fulfilling_branch_id, status);

CREATE INDEX IF NOT EXISTS idx_ibf_selling_branch_status
  ON public.interbranch_fulfillment_orders (selling_branch_id, status);
