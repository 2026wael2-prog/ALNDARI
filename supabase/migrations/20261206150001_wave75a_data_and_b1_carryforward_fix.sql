-- ============================================================================
-- Wave 75A: Wave 74B B1 Carryforward Reversal, Poisoned Cost/WAC Cleanup,
--           Service Stock Zeroing, & Historical Cash Return Status Parity
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

-- ============================================================================
-- 1. Reverse Carryforward Snapshot Inflation Included by Wave 74B on Branch B1
--    (entries 20000021..20000026 'ترحيل إقفال' were excluded by reports but summed by Wave 74B)
-- ============================================================================
DO $$
DECLARE
  v_company_id uuid;
  v_b1_id uuid;
  v_fy_id uuid;
  v_je_id uuid;
  v_closing_je_ids uuid[];
  v_src_ids uuid[];
  v_row record;
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN RETURN; END IF;

  SELECT id INTO v_b1_id FROM public.branches WHERE company_id = v_company_id AND code = 'B1' LIMIT 1;
  IF v_b1_id IS NULL THEN RETURN; END IF;

  IF EXISTS (
    SELECT 1 FROM public.journal_entries
    WHERE company_id = v_company_id
      AND branch_id = v_b1_id
      AND reference_type = 'audit_reclassification'
      AND description LIKE 'تعديل فروق الترحيل الافتتاحي (Wave 75)%'
      AND deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;

  SELECT ARRAY_AGG(je.id) INTO v_closing_je_ids
  FROM public.journal_entries je
  WHERE je.company_id = v_company_id
    AND je.status = 'posted'
    AND je.deleted_at IS NULL
    AND je.reference_type = 'opening'
    AND COALESCE(je.description, '') LIKE '%ترحيل إقفال%';

  IF v_closing_je_ids IS NULL OR ARRAY_LENGTH(v_closing_je_ids, 1) IS NULL THEN
    RETURN;
  END IF;

  SELECT id INTO v_fy_id
  FROM public.fiscal_years
  WHERE company_id = v_company_id
    AND COALESCE(is_closed, false) = false
    AND DATE '2026-12-06' BETWEEN start_date AND end_date
  ORDER BY start_date DESC LIMIT 1;

  CREATE TEMP TABLE tmp_w75_cf_fix (
    src_code text NOT NULL,
    src_id uuid NOT NULL,
    src_was_active boolean NOT NULL,
    dst_code text NOT NULL,
    dst_id uuid NOT NULL,
    cf_sar numeric NOT NULL
  ) ON COMMIT DROP;

  INSERT INTO tmp_w75_cf_fix
  SELECT
    m.src_code,
    s.id,
    COALESCE(s.is_active, true),
    m.dst_code,
    d.id,
    ROUND(SUM(jel.debit_amount - jel.credit_amount), 4) AS cf_sar
  FROM (VALUES
    ('MZ-132', '101006'),
    ('MZ-134', '101007'),
    ('MZ-135', '101007'),
    ('MZ-140', '101007'),
    ('MZ-139', '103012'),
    ('MZ-141', '103013'),
    ('MZ-143', '103011'),
    ('MZ-144', '103010'),
    ('MZ-145', '103011')
  ) AS m(src_code, dst_code)
  JOIN public.accounts s ON s.company_id = v_company_id AND s.code = m.src_code AND s.deleted_at IS NULL
  JOIN public.accounts d ON d.company_id = v_company_id AND d.code = m.dst_code AND d.deleted_at IS NULL
  JOIN public.journal_entry_lines jel
    ON jel.journal_entry_id = ANY(v_closing_je_ids)
   AND jel.account_id = s.id
   AND jel.company_id = v_company_id
   AND jel.deleted_at IS NULL
  JOIN public.journal_entries je ON je.id = jel.journal_entry_id
  WHERE COALESCE(jel.branch_id, je.branch_id) = v_b1_id
  GROUP BY m.src_code, s.id, s.is_active, m.dst_code, d.id
  HAVING ABS(ROUND(SUM(jel.debit_amount - jel.credit_amount), 4)) >= 0.0001;

  IF EXISTS (SELECT 1 FROM tmp_w75_cf_fix) THEN
    SELECT ARRAY_AGG(src_id) INTO v_src_ids FROM tmp_w75_cf_fix WHERE src_was_active = false;

    -- Temporarily re-enable deactivated legacy accounts solely to post this audit reclassification
    IF v_src_ids IS NOT NULL THEN
      UPDATE public.accounts
      SET is_active = true
      WHERE id = ANY(v_src_ids) AND company_id = v_company_id;
    END IF;

    PERFORM set_config('app.rpc_authorized', 'true', true);

    INSERT INTO public.journal_entries (
      company_id, branch_id, fiscal_year_id, entry_date,
      reference_type, description, status
    ) VALUES (
      v_company_id, v_b1_id, v_fy_id, DATE '2026-12-06',
      'audit_reclassification',
      'تعديل فروق الترحيل الافتتاحي (Wave 75) — عكس أرصدة قيود الإقفال المرحلية (2021–2026) المدمجة في Wave 74B لفرع وائل النظاري',
      'draft'
    ) RETURNING id INTO v_je_id;

    FOR v_row IN SELECT * FROM tmp_w75_cf_fix ORDER BY src_code LOOP
      IF v_row.cf_sar > 0 THEN
        INSERT INTO public.journal_entry_lines (
          journal_entry_id, account_id, company_id, branch_id,
          debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description
        ) VALUES
          (v_je_id, v_row.src_id, v_company_id, v_b1_id,
           v_row.cf_sar, 0, NULL, 'SAR', 1,
           'عكس تكرار ترحيل إقفال سنوات سابقة من ' || v_row.dst_code || ' إلى ' || v_row.src_code),
          (v_je_id, v_row.dst_id, v_company_id, v_b1_id,
           0, v_row.cf_sar, NULL, 'SAR', 1,
           'تصحيح تضخم الترحيل الافتتاحي من ' || v_row.src_code || ' (Wave 75)');
      ELSE
        INSERT INTO public.journal_entry_lines (
          journal_entry_id, account_id, company_id, branch_id,
          debit_amount, credit_amount, foreign_amount, currency_code, exchange_rate, description
        ) VALUES
          (v_je_id, v_row.dst_id, v_company_id, v_b1_id,
           ABS(v_row.cf_sar), 0, NULL, 'SAR', 1,
           'تصحيح رصيد الترحيل الافتتاحي الدائن من ' || v_row.src_code || ' (Wave 75)'),
          (v_je_id, v_row.src_id, v_company_id, v_b1_id,
           0, ABS(v_row.cf_sar), NULL, 'SAR', 1,
           'عكس تكرار ترحيل إقفال سنوات سابقة إلى ' || v_row.src_code);
      END IF;
    END LOOP;

    UPDATE public.journal_entries SET status = 'posted' WHERE id = v_je_id;

    IF v_src_ids IS NOT NULL THEN
      UPDATE public.accounts
      SET is_active = false
      WHERE id = ANY(v_src_ids) AND company_id = v_company_id;
    END IF;
  END IF;
END $$;

-- ============================================================================
-- 2. Clean Remaining YER/Pack-Poisoned Product Costs & Poisoned WAC + Service Stock
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.product_cost_cleanup_backup_wave75 (
  product_id uuid PRIMARY KEY,
  sku text,
  old_cost_price numeric,
  old_purchase_price numeric,
  new_cost_price numeric,
  new_purchase_price numeric,
  reason text,
  cleaned_at timestamptz DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.product_stock_wac_backup_wave75 (
  product_stock_id uuid PRIMARY KEY,
  product_id uuid,
  warehouse_id uuid,
  old_quantity numeric,
  old_weighted_avg_cost numeric,
  new_quantity numeric,
  new_weighted_avg_cost numeric,
  reason text,
  cleaned_at timestamptz DEFAULT now()
);

ALTER TABLE public.product_cost_cleanup_backup_wave75 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_stock_wac_backup_wave75 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.product_cost_cleanup_backup_wave75 FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_stock_wac_backup_wave75 FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  v_company_id uuid;
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN RETURN; END IF;

  INSERT INTO public.product_cost_cleanup_backup_wave75 (
    product_id, sku, old_cost_price, old_purchase_price, new_cost_price, new_purchase_price, reason
  )
  SELECT
    p.id, p.sku, p.cost_price, p.purchase_price,
    CASE
      WHEN p.sku = '001-04887' THEN 11.75
      WHEN p.sku = '001-03987' THEN 12.00
      WHEN p.sku IN ('1007671', '1007457', '1008930', '1007414') THEN ROUND(p.sale_price * 0.80, 2)
      ELSE p.purchase_price
    END,
    CASE
      WHEN p.sku = '001-04887' THEN 11.75
      WHEN p.sku = '001-03987' THEN 12.00
      ELSE p.purchase_price
    END,
    CASE
      WHEN p.sku IN ('001-04887', '001-03987') THEN 'yer_poisoned_cost_and_purchase_fixed_from_history'
      WHEN p.sku IN ('1007671', '1007457', '1008930', '1007414') THEN 'yer_poisoned_cost_zero_purchase_fixed_from_sale_margin'
      WHEN p.sku = '003-08581' THEN 'pack_cost_vs_unit_sale_fixed_from_purchase_price'
      ELSE 'yer_poisoned_cost_fixed_from_purchase_price'
    END
  FROM public.products p
  WHERE p.company_id = v_company_id
    AND p.deleted_at IS NULL
    AND (
      (p.sku IN (
        '003-05472-1','001-05734','003-11165','001-09215','003-09339','001-10590-1',
        '001-09968','003-10114','003-11032','003-06533','001-10297','001-09369',
        '001-09316','003-08389','1005980','003-08581'
      ) AND p.cost_price > COALESCE(NULLIF(p.purchase_price, 0), 0) * 5 AND COALESCE(p.purchase_price, 0) > 0)
      OR (p.sku = '001-04887' AND p.cost_price > 1000)
      OR (p.sku = '001-03987' AND p.cost_price > 1000)
      OR (p.sku IN ('1007671','1007457','1008930','1007414') AND p.cost_price > 1000)
    )
  ON CONFLICT (product_id) DO NOTHING;

  UPDATE public.products p
  SET cost_price = b.new_cost_price,
      purchase_price = b.new_purchase_price,
      updated_at = now()
  FROM public.product_cost_cleanup_backup_wave75 b
  WHERE p.id = b.product_id
    AND p.company_id = v_company_id
    AND (p.cost_price IS DISTINCT FROM b.new_cost_price OR p.purchase_price IS DISTINCT FROM b.new_purchase_price);

  INSERT INTO public.product_stock_wac_backup_wave75 (
    product_stock_id, product_id, warehouse_id, old_quantity, old_weighted_avg_cost, new_quantity, new_weighted_avg_cost, reason
  )
  SELECT
    ps.id, ps.product_id, ps.warehouse_id, ps.quantity, ps.weighted_avg_cost,
    CASE WHEN p.item_type = 'service' THEN 0 ELSE ps.quantity END,
    CASE WHEN p.item_type = 'service' THEN 0 ELSE p.cost_price END,
    CASE WHEN p.item_type = 'service' THEN 'service_item_nonzero_stock_zeroed' ELSE 'poisoned_wac_reset_to_clean_cost' END
  FROM public.product_stock ps
  JOIN public.products p ON p.id = ps.product_id AND p.deleted_at IS NULL
  WHERE p.company_id = v_company_id
    AND (
      (p.item_type = 'service' AND ps.quantity <> 0)
      OR (
        p.item_type <> 'service'
        AND p.cost_price > 0
        AND p.sale_price > 0
        AND p.cost_price <= p.sale_price * 1.1
        AND ps.weighted_avg_cost > GREATEST(p.sale_price * 2.5, p.cost_price * 3)
      )
    )
  ON CONFLICT (product_stock_id) DO NOTHING;

  UPDATE public.product_stock ps
  SET quantity = b.new_quantity,
      weighted_avg_cost = b.new_weighted_avg_cost,
      updated_at = now()
  FROM public.product_stock_wac_backup_wave75 b
  WHERE ps.id = b.product_stock_id
    AND ps.company_id = v_company_id
    AND (ps.quantity IS DISTINCT FROM b.new_quantity OR ps.weighted_avg_cost IS DISTINCT FROM b.new_weighted_avg_cost);
END $$;

-- ============================================================================
-- 3. Reconcile Historical Cash Returns Status ('posted' -> 'paid') Safely
-- ============================================================================
DO $$
DECLARE
  v_company_id uuid;
BEGIN
  SELECT id INTO v_company_id FROM public.companies WHERE is_active = true LIMIT 1;
  IF v_company_id IS NULL THEN RETURN; END IF;

  PERFORM set_config('app.rpc_authorized', 'true', true);
  PERFORM set_config('app.updating_sales_invoice', 'true', true);

  UPDATE public.invoices i
  SET status = 'paid',
      paid_amount = COALESCE(i.total_amount, 0),
      advance_payment = COALESCE(i.total_amount, 0),
      updated_at = now()
  WHERE i.company_id = v_company_id
    AND i.deleted_at IS NULL
    AND i.type IN ('sale_return', 'purchase_return')
    AND LOWER(TRIM(COALESCE(i.payment_method, ''))) = 'cash'
    AND i.status = 'posted'
    AND COALESCE(i.total_amount, 0) > 0
    AND EXISTS (
      SELECT 1 FROM public.journal_entries je
      WHERE je.reference_id = i.id AND je.status = 'posted' AND je.deleted_at IS NULL
    );

  PERFORM set_config('app.updating_sales_invoice', 'false', true);
END $$;

COMMIT;
