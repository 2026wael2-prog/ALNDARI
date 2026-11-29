-- Wave 58: Merge duplicate 'موسسة بامسق فرع الغيضة' into 'بامسق الغيظة 771717585/ عبد الرحمن العمودي' as dual-role ('both')
-- and reclassify 'صادق القرحي' as 'supplier' (keeping 'يسري العليمي الوكالة' as 'customer').
-- Company: 7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47

DO $$
DECLARE
  v_company_id uuid := '7f3a9c21-5b4e-4d8a-9e12-6c0d3b8a5f47';
  v_source_id uuid := 'c6053345-f0eb-48b0-ae7a-c115af4c724e'; -- موسسة بامسق فرع الغيضة
  v_target_id uuid := 'f0f3c015-0854-46d7-b0cd-a0ec9dd7fa04'; -- بامسق الغيظة 771717585/ عبد الرحمن العمودي
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.parties
    WHERE id = v_source_id AND company_id = v_company_id AND deleted_at IS NULL
  ) AND EXISTS (
    SELECT 1 FROM public.parties
    WHERE id = v_target_id AND company_id = v_company_id AND deleted_at IS NULL
  ) THEN
    UPDATE public.invoices
    SET party_id = v_target_id
    WHERE company_id = v_company_id AND party_id = v_source_id;

    UPDATE public.payments
    SET party_id = v_target_id
    WHERE company_id = v_company_id AND party_id = v_source_id;

    -- Set app.reposting_doc right before journal_entry_lines because payment triggers reset it
    PERFORM set_config('app.reposting_doc', 'true', true);

    UPDATE public.journal_entry_lines
    SET party_id = v_target_id
    WHERE company_id = v_company_id AND party_id = v_source_id;

    PERFORM set_config('app.reposting_doc', 'false', true);

    UPDATE public.quotations
    SET party_id = v_target_id
    WHERE company_id = v_company_id AND party_id = v_source_id;

    UPDATE public.debt_payment_promises
    SET party_id = v_target_id
    WHERE party_id = v_source_id;

    UPDATE public.debt_message_log
    SET party_id = v_target_id
    WHERE party_id = v_source_id;

    UPDATE public.debt_reminder_queue
    SET party_id = v_target_id
    WHERE party_id = v_source_id;

    UPDATE public.debt_collector_assignments
    SET party_id = v_target_id
    WHERE party_id = v_source_id;

    UPDATE public.debt_opt_outs d
    SET party_id = v_target_id
    WHERE d.party_id = v_source_id
      AND NOT EXISTS (SELECT 1 FROM public.debt_opt_outs t WHERE t.party_id = v_target_id AND t.company_id = d.company_id);

    UPDATE public.recurring_rent_schedules SET party_id = v_target_id WHERE party_id = v_source_id;
    UPDATE public.inv_intelligence_recommendations SET supplier_id = v_target_id WHERE supplier_id = v_source_id;
    UPDATE public.supplier_ratings SET supplier_id = v_target_id WHERE supplier_id = v_source_id;
    UPDATE public.supplier_price_history SET supplier_id = v_target_id WHERE supplier_id = v_source_id;
    UPDATE public.customer_activities SET customer_id = v_target_id WHERE customer_id = v_source_id;
    UPDATE public.customer_notes SET customer_id = v_target_id WHERE customer_id = v_source_id;

    UPDATE public.customer_tag_assignments s
    SET customer_id = v_target_id
    WHERE s.customer_id = v_source_id
      AND NOT EXISTS (SELECT 1 FROM public.customer_tag_assignments t WHERE t.customer_id = v_target_id AND t.tag_id = s.tag_id);

    UPDATE public.product_supplier_prices s
    SET supplier_id = v_target_id
    WHERE s.supplier_id = v_source_id
      AND NOT EXISTS (SELECT 1 FROM public.product_supplier_prices t WHERE t.supplier_id = v_target_id AND t.product_id = s.product_id);

    UPDATE public.prc_suppliers s
    SET party_id = v_target_id
    WHERE s.party_id = v_source_id AND s.company_id = v_company_id
      AND NOT EXISTS (SELECT 1 FROM public.prc_suppliers t WHERE t.party_id = v_target_id AND t.company_id = s.company_id);

    UPDATE public.parties
    SET name = 'مؤسسة بامسق فرع الغيضة 771717585 / عبد الرحمن العمودي',
        phone = '771717585',
        phone_secondary = COALESCE(NULLIF(phone_secondary, ''), '771312202'),
        type = 'both',
        branch_id = NULL,
        is_collectible = true,
        updated_at = NOW()
    WHERE id = v_target_id
      AND company_id = v_company_id
      AND deleted_at IS NULL;

    UPDATE public.parties
    SET deleted_at = NOW(),
        updated_at = NOW()
    WHERE id = v_source_id
      AND company_id = v_company_id
      AND deleted_at IS NULL;
  END IF;

  -- Reclassify صادق القرحي as supplier (يسري العليمي remains customer)
  UPDATE public.parties
  SET type = 'supplier',
      updated_at = NOW()
  WHERE id = 'e3af3118-36de-422e-830b-ee7776768657'
    AND company_id = v_company_id
    AND deleted_at IS NULL;
END $$;
