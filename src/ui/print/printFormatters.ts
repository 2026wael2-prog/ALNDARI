/**
 * Formatting helpers specifically for printed documents (invoices, receipts, etc.).
 */

/**
 * Truncates a product name to the first `maxWords` words for clean, compact invoice printing.
 * Leaves database and UI product names untouched.
 */
export const truncatePrintProductName = (
  name: string | null | undefined,
  maxWords = 3
): string => {
  const trimmed = (name ?? '').trim();
  if (!trimmed) return '';
  if (maxWords <= 0) return '';
  return trimmed.split(/\s+/).slice(0, maxWords).join(' ');
};
