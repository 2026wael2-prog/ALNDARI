/**
 * Currency <-> Cashbox tight coupling utilities.
 *
 * Ensures every currency (SAR, YER, etc.) automatically stays bound to its matching
 * cashbox/exchange account when creating or editing invoices, POS payments, or bonds.
 */

export interface CurrencyBindableAccount {
  id: string;
  code?: string | null;
  name_ar?: string | null;
  name?: string | null;
  currency_code?: string | null;
  cashbox_id?: string | null;
}

const CURRENCY_KEYWORDS: Record<string, string[]> = {
  SAR: ['سعودي', 'ريال سعودي', 'sar'],
  YER: ['يمني', 'ريال يمني', 'yer'],
  OMR: ['عماني', 'ريال عماني', 'omr'],
  USD: ['دولار', 'usd'],
};

const getAccountLabel = (account: CurrencyBindableAccount): string =>
  `${account.name_ar ?? account.name ?? ''} ${account.code ?? ''}`.toLowerCase();

export const isCashboxLikeAccount = (account: CurrencyBindableAccount): boolean => {
  if (account.cashbox_id) return true;
  const code = (account.code ?? '').trim().toUpperCase();
  if (code.startsWith('101') || code.startsWith('MZ-13')) return true;
  const label = getAccountLabel(account);
  return label.includes('صندوق') && !label.includes('صراف');
};

export const doesAccountMatchCurrency = (
  account: CurrencyBindableAccount,
  targetCurrency: string
): boolean => {
  const normTarget = (targetCurrency || 'SAR').trim().toUpperCase();
  const accCurr = (account.currency_code ?? '').trim().toUpperCase();
  if (accCurr !== '') {
    return accCurr === normTarget;
  }
  const searchable = getAccountLabel(account);
  const terms = CURRENCY_KEYWORDS[normTarget] ?? [normTarget.toLowerCase()];
  return terms.some(term => searchable.includes(term));
};

/**
 * Filters a list of treasury accounts to those matching `targetCurrency`.
 * Falls back to the full list only if zero accounts match.
 */
export const filterAccountsByCurrency = <T extends CurrencyBindableAccount>(
  accounts: readonly T[] | undefined,
  targetCurrency: string
): T[] => {
  if (!accounts || accounts.length === 0) return [];
  const matched = accounts.filter(acc => doesAccountMatchCurrency(acc, targetCurrency));
  return matched.length > 0 ? matched : [...accounts];
};

/**
 * Resolves the best treasury account for `targetCurrency`:
 * 1. Keeps `currentAccountId` if it exists in `accounts` and matches `targetCurrency`.
 * 2. Otherwise selects a cashbox account (`101*` / `cashbox_id`) matching `targetCurrency`.
 * 3. Otherwise selects any payment/exchange account matching `targetCurrency`.
 * 4. Falls back to the first available account.
 */
export const resolveCashboxForCurrency = <T extends CurrencyBindableAccount>(
  accounts: readonly T[] | undefined,
  targetCurrency: string,
  currentAccountId?: string | null
): T | undefined => {
  if (!accounts || accounts.length === 0) return undefined;

  if (currentAccountId) {
    const existing = accounts.find(acc => acc.id === currentAccountId);
    if (existing && doesAccountMatchCurrency(existing, targetCurrency)) {
      return existing;
    }
  }

  const exactCashbox = accounts.find(
    acc => isCashboxLikeAccount(acc) && doesAccountMatchCurrency(acc, targetCurrency)
  );
  if (exactCashbox) return exactCashbox;

  const anyCurrencyMatch = accounts.find(acc => doesAccountMatchCurrency(acc, targetCurrency));
  if (anyCurrencyMatch) return anyCurrencyMatch;

  return accounts[0];
};
