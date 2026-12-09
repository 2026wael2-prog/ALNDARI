/* eslint-disable complexity, max-lines-per-function, @typescript-eslint/explicit-function-return-type, @typescript-eslint/strict-boolean-expressions, @typescript-eslint/prefer-nullish-coalescing */
import { useMemo } from 'react';
import type { Bond } from '../types';
import type { BondsQuickAnalytics, BondsQuickTotals } from '../components/BondsQuickKpiBar';
import { toBaseCurrency } from '../../../core/utils';
import { logger } from '../../../core/utils/logger';

export const toBondBaseAmount = (b: Bond): number => {
  if (typeof b.base_amount === 'number' && Number.isFinite(b.base_amount)) return b.base_amount;
  const currencyCode = (b.currency_code || 'SAR').toUpperCase().trim();
  if (currencyCode === 'SAR') {
    return b.amount || 0;
  }
  try {
    return toBaseCurrency({
      amount: b.amount || 0,
      currency_code: currencyCode,
      exchange_rate: b.exchange_rate ?? null,
    });
  } catch (err) {
    logger.warn(
      'useBondsTotals',
      `Skipping unconverted bond amount for foreign currency ${currencyCode}:`,
      err
    );
    return 0;
  }
};

export function useBondsTotals(
  serverAnalytics: unknown,
  allBondsData: Bond[] | undefined,
  isFiltered = false
): { totals: BondsQuickTotals; analytics: BondsQuickAnalytics } {
  const analytics = useMemo(() => {
    // If active filter is applied, calculate dynamically from filtered bonds data
    const allBonds = allBondsData || [];
    const localTotal = allBonds.reduce((sum, b) => sum + toBondBaseAmount(b), 0);
    const localCount = allBonds.length;

    if (isFiltered) {
      const avg = localCount > 0 ? localTotal / localCount : 0;
      return {
        avgAmount: Math.round(avg * 100) / 100,
        count: localCount,
      };
    }

    const safeAnalytics = serverAnalytics as Record<string, unknown> | null;
    const serverCount =
      Number(safeAnalytics?.totalCount ?? safeAnalytics?.count ?? 0) || 0;
    const serverTotal = Number(safeAnalytics?.totalAmount ?? 0) || 0;

    const resolvedTotal = serverTotal > 0 ? serverTotal : localTotal;
    const resolvedCount = serverCount > 0 ? serverCount : localCount;
    const serverAvg = Number(safeAnalytics?.avgAmount ?? 0) || 0;
    const resolvedAvg =
      serverAvg > 0 ? serverAvg : resolvedCount > 0 ? resolvedTotal / resolvedCount : 0;

    return {
      avgAmount: Math.round(resolvedAvg * 100) / 100,
      count: resolvedCount,
    };
  }, [serverAnalytics, allBondsData, isFiltered]);

  const totals = useMemo(() => {
    // If active filter is applied, compute totals strictly from filtered bonds,
    // while preserving server totals for the opposite bond type when only a single tab is loaded.
    if (isFiltered) {
      const allBonds = allBondsData || [];
      const receiptBonds = allBonds.filter(b => b.type === 'receipt');
      const paymentBonds = allBonds.filter(b => b.type === 'payment');
      const hasReceipts = receiptBonds.length > 0;
      const hasPayments = paymentBonds.length > 0;

      const safeAnalytics = serverAnalytics as Record<string, unknown> | null;
      const nestedTotals = (safeAnalytics?.totals as Record<string, number> | undefined) ?? undefined;
      const srvReceiptCount = Number(nestedTotals?.receiptCount ?? safeAnalytics?.receiptCount ?? 0);
      const srvReceiptAmount = Number(nestedTotals?.receiptAmount ?? safeAnalytics?.receiptAmount ?? 0);
      const srvPaymentCount = Number(nestedTotals?.paymentCount ?? safeAnalytics?.paymentCount ?? 0);
      const srvPaymentAmount = Number(nestedTotals?.paymentAmount ?? safeAnalytics?.paymentAmount ?? 0);

      const receiptAmount = hasReceipts
        ? receiptBonds.reduce((s, b) => s + toBondBaseAmount(b), 0)
        : hasPayments
          ? srvReceiptAmount
          : 0;
      const paymentAmount = hasPayments
        ? paymentBonds.reduce((s, b) => s + toBondBaseAmount(b), 0)
        : hasReceipts
          ? srvPaymentAmount
          : 0;
      return {
        receiptCount: hasReceipts ? receiptBonds.length : hasPayments ? srvReceiptCount : 0,
        receiptAmount,
        paymentCount: hasPayments ? paymentBonds.length : hasReceipts ? srvPaymentCount : 0,
        paymentAmount,
        netAmount: Math.round((receiptAmount - paymentAmount) * 100) / 100,
      };
    }

    const safeAnalytics = serverAnalytics as Record<string, unknown> | null;
    // Support both flat `get_bonds_stats` payload (receiptAmount/paymentAmount at root)
    // and legacy nested `totals` shape so SQL aggregate totals are always authoritative.
    const nestedTotals = (safeAnalytics?.totals as Record<string, number> | undefined) ?? undefined;
    const serverReceiptCount = Number(
      nestedTotals?.receiptCount ?? safeAnalytics?.receiptCount ?? 0
    );
    const serverReceiptAmount = Number(
      nestedTotals?.receiptAmount ?? safeAnalytics?.receiptAmount ?? 0
    );
    const serverPaymentCount = Number(
      nestedTotals?.paymentCount ?? safeAnalytics?.paymentCount ?? 0
    );
    const serverPaymentAmount = Number(
      nestedTotals?.paymentAmount ?? safeAnalytics?.paymentAmount ?? 0
    );

    if (
      serverReceiptCount > 0 ||
      serverPaymentCount > 0 ||
      serverReceiptAmount > 0 ||
      serverPaymentAmount > 0
    ) {
      const netAmount =
        nestedTotals?.netAmount !== undefined
          ? nestedTotals.netAmount
          : Math.round((serverReceiptAmount - serverPaymentAmount) * 100) / 100;
      return {
        receiptCount: serverReceiptCount,
        receiptAmount: serverReceiptAmount,
        paymentCount: serverPaymentCount,
        paymentAmount: serverPaymentAmount,
        netAmount,
      };
    }

    // Local fallback: compute from ALL loaded bonds
    const allBonds = allBondsData || [];
    const receiptBonds = allBonds.filter(b => b.type === 'receipt');
    const paymentBonds = allBonds.filter(b => b.type === 'payment');
    const receiptAmount = receiptBonds.reduce((s, b) => s + toBondBaseAmount(b), 0);
    const paymentAmount = paymentBonds.reduce((s, b) => s + toBondBaseAmount(b), 0);
    return {
      receiptCount: receiptBonds.length,
      receiptAmount,
      paymentCount: paymentBonds.length,
      paymentAmount,
      netAmount: receiptAmount - paymentAmount,
    };
  }, [serverAnalytics, allBondsData, isFiltered]);

  return { totals, analytics };
}
