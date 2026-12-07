/**
 * Formatting helpers specifically for printed documents (invoices, receipts, etc.).
 */

export interface PrintProductNameOptions {
  partNumber?: string | null | undefined;
  sku?: string | null | undefined;
}

const escapeRegExp = (value: string): string => value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/**
 * Detects standalone part-number / SKU / product-code tokens (e.g. `04465-0K240`,
 * `AZ-8UTYZ4CC`, `003-10898`, `SL-1666`, `1016521`, `SK20HR11`) so they never
 * appear on printed invoices even when embedded inside a product name.
 */
const isProductCodeToken = (token: string): boolean => {
  const cleaned = token.replace(/^[\(\[\{\-–—/|:#.,]+|[\)\]\}\-–—/|:#.,]+$/g, '');
  if (!cleaned) return true;
  // Code with hyphen/slash/underscore containing at least one digit (e.g. 04465-0K240, 003-10898, SL-1666)
  if (/^[A-Za-z0-9]+[-/_][A-Za-z0-9-/_]+$/.test(cleaned) && /\d/.test(cleaned)) {
    return true;
  }
  // Pure numeric product code of 5+ digits (e.g. 1016521, 1027761)
  if (/^\d{5,}$/.test(cleaned)) {
    return true;
  }
  // Latin alphanumeric code mixing letters and digits (e.g. SK20HR11, KA24, EN200)
  if (/^[A-Za-z0-9]+$/.test(cleaned) && /[A-Za-z]/.test(cleaned) && /\d/.test(cleaned)) {
    return true;
  }
  return false;
};

/**
 * Strips any part number / SKU codes and truncates a product name to the first
 * `maxWords` words (default: 3) for clean, compact invoice printing.
 * Leaves database and UI product names untouched.
 */
export const truncatePrintProductName = (
  name: string | null | undefined,
  maxWords = 3,
  options?: PrintProductNameOptions
): string => {
  let text = (name ?? '').trim();
  if (!text || maxWords <= 0) return '';

  // Remove exact partNumber / sku occurrences if provided
  for (const rawCode of [options?.partNumber, options?.sku]) {
    const code = (rawCode ?? '').trim();
    if (code.length >= 3) {
      text = text.replace(new RegExp(escapeRegExp(code), 'gi'), ' ');
    }
  }

  // Filter out standalone code tokens and empty punctuation separators
  const words = text
    .split(/\s+/)
    .map(w => w.replace(/^[\(\[\{]+|[\)\]\}]+$/g, ''))
    .filter(w => w.length > 0 && !/^[-–—/|:#.,]+$/.test(w) && !isProductCodeToken(w));

  return words.slice(0, maxWords).join(' ');
};
