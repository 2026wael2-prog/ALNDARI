-- ============================================================================
-- Wave 72: Production-Safe Batched Archival for audit_logs (AUD-010)
--   - Adds index on audit_logs_archive (company_id, created_at DESC)
--   - Adds public.fn_archive_old_audit_logs(p_retention_days, p_batch_limit)
--     to atomically move aged audit_logs rows to audit_logs_archive in batches
--     without table locks or data loss.
--   - Revokes PUBLIC/anon execute privileges (owner/admin/service_role only).
-- Date: 2026-12-06
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

CREATE INDEX IF NOT EXISTS idx_audit_logs_archive_company_created
  ON public.audit_logs_archive (company_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.fn_archive_old_audit_logs(
  p_retention_days integer DEFAULT 90,
  p_batch_limit integer DEFAULT 50000
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_cutoff     timestamptz;
  v_limit      integer;
  v_moved      integer := 0;
BEGIN
  IF auth.role() <> 'service_role' AND NOT public.user_is_admin_or_manager() AND NOT public.is_super_admin() THEN
    RAISE EXCEPTION 'access_denied: يتطلب صلاحية مدير أو نظام لأرشفة سجلات التدقيق' USING ERRCODE = '42501';
  END IF;

  IF COALESCE(p_retention_days, 90) < 30 THEN
    RAISE EXCEPTION 'invalid_retention_days: الحد الأدنى للاحتفاظ بسجلات التدقيق النشطة هو 30 يوماً' USING ERRCODE = '22023';
  END IF;

  v_cutoff := NOW() - make_interval(days => COALESCE(p_retention_days, 90));
  v_limit  := LEAST(GREATEST(COALESCE(p_batch_limit, 50000), 100), 100000);

  WITH doomed AS (
    SELECT id
    FROM public.audit_logs
    WHERE created_at < v_cutoff
    ORDER BY created_at ASC
    LIMIT v_limit
    FOR UPDATE SKIP LOCKED
  ),
  deleted_rows AS (
    DELETE FROM public.audit_logs a
    USING doomed d
    WHERE a.id = d.id
    RETURNING a.id, a.company_id, a.user_id, a.action, a.entity, a.entity_id, a.details, a.created_at, a.updated_at
  ),
  inserted_rows AS (
    INSERT INTO public.audit_logs_archive (
      id, company_id, user_id, action, entity, entity_id, details, created_at, updated_at
    )
    SELECT id, company_id, user_id, action, entity, entity_id, details, created_at, updated_at
    FROM deleted_rows
    ON CONFLICT DO NOTHING
    RETURNING id
  )
  SELECT COUNT(*) INTO v_moved FROM inserted_rows;

  RETURN jsonb_build_object(
    'archived_count', v_moved,
    'cutoff', v_cutoff,
    'retention_days', COALESCE(p_retention_days, 90)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_archive_old_audit_logs(integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_archive_old_audit_logs(integer, integer) TO authenticated, service_role;

COMMIT;
