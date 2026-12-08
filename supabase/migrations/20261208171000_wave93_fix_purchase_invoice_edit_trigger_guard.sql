-- =============================================================================
-- Wave 93: Fix update_purchase_invoice_v2 colliding with fn_auto_post_invoice_journal
-- Root cause: update_purchase_invoice_v2 sets app.updating_purchase_invoice = 'true'
-- and handles its own reversal + reposting, but fn_auto_post_invoice_journal only
-- checked app.updating_sales_invoice / app.voiding_invoice, causing a duplicate
-- uq_journal_entry_per_document_reference (23505) error when editing a purchase
-- invoice (e.g., converting cash -> credit).
-- =============================================================================

DO $$
DECLARE
  v_def text;
  v_new text;
BEGIN
  SELECT pg_get_functiondef(oid) INTO v_def
  FROM pg_proc
  WHERE proname = 'fn_auto_post_invoice_journal'
    AND pronamespace = 'public'::regnamespace;

  IF v_def IS NULL OR v_def LIKE '%app.updating_purchase_invoice%' THEN
    RETURN;
  END IF;

  v_new := replace(
    v_def,
    'IF current_setting(''app.updating_sales_invoice'', true) = ''true''',
    'IF current_setting(''app.updating_sales_invoice'', true) = ''true''' || E'\n     OR current_setting(''app.updating_purchase_invoice'', true) = ''true'''
  );

  IF v_new <> v_def THEN
    EXECUTE v_new;
  END IF;
END $$;
