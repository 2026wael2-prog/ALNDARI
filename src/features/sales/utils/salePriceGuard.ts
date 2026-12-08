import { toBaseCurrency } from '@/core/utils/currencyUtils';

export interface SalePriceGuardItem {
  name: string;
  quantity: number;
  unitPrice: number;
  /** Per-line discount amount in document currency (optional). */
  discountAmount?: number | undefined;
  /** Product cost / purchase price in base currency (SAR). */
  costPrice?: number | undefined;
}

export interface BelowCostViolation {
  name: string;
  netUnitPriceBase: number;
  costPrice: number;
}

const FX_TOLERANCE_SAR = 0.01;

/**
 * Checks whether any sales line item is being sold below its SAR purchase/cost price
 * (after accounting for per-line discount and foreign-currency conversion to SAR).
 */
export function findBelowCostSaleItem(
  items: readonly SalePriceGuardItem[],
  currencyCode: string | null | undefined,
  exchangeRate: number | null | undefined
): BelowCostViolation | null {
  const curr = (currencyCode || 'SAR').toUpperCase();
  const rate = Number(exchangeRate) || 1;

  for (const item of items) {
    const cost = Number(item.costPrice) || 0;
    const qty = Number(item.quantity) || 0;
    if (cost <= 0 || qty <= 0) continue;

    const grossUnit = Number(item.unitPrice) || 0;
    const lineDiscount = Math.max(0, Number(item.discountAmount) || 0);
    const netUnitDoc = Math.max(0, grossUnit - lineDiscount / qty);

    const netUnitBase =
      curr === 'SAR'
        ? netUnitDoc
        : toBaseCurrency({ amount: netUnitDoc, currency_code: curr, exchange_rate: rate });

    if (netUnitBase + FX_TOLERANCE_SAR < cost) {
      return {
        name: item.name || 'صنف غير محدد',
        netUnitPriceBase: Math.round(netUnitBase * 100) / 100,
        costPrice: Math.round(cost * 100) / 100,
      };
    }
  }

  return null;
}

export function formatBelowCostError(violation: BelowCostViolation): string {
  return `يُمنع البيع بأقل من سعر الشراء للمنتج "${violation.name}" — صافي سعر البيع (${violation.netUnitPriceBase} ر.س) أقل من سعر الشراء (${violation.costPrice} ر.س)`;
}
