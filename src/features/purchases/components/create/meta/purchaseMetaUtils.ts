import type { PaymentAccount } from '../../../../accounting/hooks/usePaymentAccounts';
import { resolveCashboxForCurrency } from '../../../../accounting/utils/currencyCashboxBinding';
import type { Warehouse as WarehouseType } from '../../../../inventory/types';

export const isPaymentAccount = (value: unknown): value is PaymentAccount => {
  if (typeof value !== 'object' || value === null) return false;
  const row = value as Record<string, unknown>;
  return (
    typeof row.id === 'string' &&
    typeof row.name_ar === 'string' &&
    typeof row.currency_code === 'string'
  );
};

export const isWarehouse = (value: unknown): value is WarehouseType => {
  if (typeof value !== 'object' || value === null) return false;
  const row = value as Record<string, unknown>;
  return typeof row.id === 'string' && typeof row.name_ar === 'string';
};

export const findMatchingAccount = (
  accounts: PaymentAccount[],
  currency: string
): PaymentAccount | undefined => resolveCashboxForCurrency(accounts, currency);
