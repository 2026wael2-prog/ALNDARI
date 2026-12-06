/**
 * Builds a canonical scope identifier for React Query `meta` so `placeholderData`
 * never flashes rows/KPIs from a previously selected company or branch.
 */
export function buildQueryScopeMeta(
  companyId?: string | null,
  branchId?: string | null
): { scopeToken: string } {
  return {
    scopeToken: `${companyId ?? ''}:${branchId ?? 'all'}`,
  };
}

/**
 * React Query v5 `placeholderData` guard: preserves `previousData` only while the
 * active `(companyId, branchId)` scope matches the previous query's `meta.scopeToken`.
 */
export function keepPreviousDataIfSameScope(
  companyId?: string | null,
  branchId?: string | null
): <T>(
  previousData: T | undefined,
  previousQuery?: { meta?: Record<string, unknown> | undefined }
) => T | undefined {
  const expectedToken = `${companyId ?? ''}:${branchId ?? 'all'}`;
  return <T>(
    previousData: T | undefined,
    previousQuery?: { meta?: Record<string, unknown> | undefined }
  ): T | undefined => {
    if (previousData === undefined || previousQuery === undefined) return undefined;
    const prevToken = (previousQuery.meta as { scopeToken?: string } | undefined)?.scopeToken;
    return prevToken === expectedToken ? previousData : undefined;
  };
}
