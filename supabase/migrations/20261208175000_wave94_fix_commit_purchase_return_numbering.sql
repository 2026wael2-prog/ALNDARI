-- =============================================================================
-- Wave 94: Fix commit_purchase_return referencing non-existent numbering_sequences
-- Root cause: commit_purchase_return queried public.numbering_sequences (which
-- does not exist, throwing 42P01 -> PostgREST HTTP 404). Replace with direct
-- public.generate_invoice_number(p_company_id, 'purchase_return', p_branch_id)
-- and set app.updating_purchase_invoice = 'true' before posting status update
-- so fn_auto_post_invoice_journal does not double-post a journal entry.
-- =============================================================================

DO $$
DECLARE
  v_def text;
  v_new text;
BEGIN
  SELECT pg_get_functiondef(oid) INTO v_def
  FROM pg_proc
  WHERE proname = 'commit_purchase_return'
    AND pronamespace = 'public'::regnamespace;

  IF v_def IS NULL THEN
    RETURN;
  END IF;

  v_new := regexp_replace(
    v_def,
    'SELECT COALESCE\(prefix, ''PRET-''\).*?END IF;',
    'v_invoice_number := public.generate_invoice_number(p_company_id, ''purchase_return'', p_branch_id);',
    's'
  );

  IF v_new NOT LIKE '%app.updating_purchase_invoice%' THEN
    v_new := replace(
      v_new,
      'PERFORM set_config(''app.rpc_authorized'', ''true'', true);',
      'PERFORM set_config(''app.rpc_authorized'', ''true'', true);' || E'\n  PERFORM set_config(''app.updating_purchase_invoice'', ''true'', true);'
    );
  END IF;

  IF v_new <> v_def THEN
    EXECUTE v_new;
  END IF;
END $$;
