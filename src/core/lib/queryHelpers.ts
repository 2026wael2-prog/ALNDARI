/**
 * Builds a canonical scope identifier for React Query `meta` so `placeholderData`
 * never flashes rows/KPIs from a previously selected company or branch.
 * `extraScope` (e.g. a dashboard period) can tighten the scope further.
 */
export function buildQueryScopeMeta(
  companyId?: string | null,
  branchId?: string | null,
  extraScope?: string | null
): { scopeToken: string } {
  const base = `${companyId ?? ''}:${branchId ?? 'all'}`;
  return {
    scopeToken: extraScope != null && extraScope !== '' ? `${base}:${extraScope}` : base,
  };
}

/**
 * React Query v5 `placeholderData` guard: preserves `previousData` only while the
 * active `(companyId, branchId)` scope matches the previous query's `meta.scopeToken`.
 */
export function keepPreviousDataIfSameScope(
  companyId?: string | null,
  branchId?: string | null,
  extraScope?: string | null
): <T>(
  previousData: T | undefined,
  previousQuery?: { meta?: Record<string, unknown> | undefined }
) => T | undefined {
  const base = `${companyId ?? ''}:${branchId ?? 'all'}`;
  const expectedToken = extraScope != null && extraScope !== '' ? `${base}:${extraScope}` : base;
  return <T>(
    previousData: T | undefined,
    previousQuery?: { meta?: Record<string, unknown> | undefined }
  ): T | undefined => {
    if (previousData === undefined || previousQuery === undefined) return undefined;
    const prevToken = (previousQuery.meta as { scopeToken?: string } | undefined)?.scopeToken;
    return prevToken === expectedToken ? previousData : undefined;
  };
}
