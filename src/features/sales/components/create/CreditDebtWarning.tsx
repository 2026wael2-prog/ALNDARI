/* eslint-disable max-lines-per-function */
import type React from 'react';
import { useEffect, useMemo, useRef } from 'react';
import { TriangleAlert } from 'lucide-react';
import { useCustomerCreditAlert } from '../../hooks/useCustomerCreditAlert';
import { useAuthStore } from '../../../auth/store';
import { useFeedbackStore } from '../../../feedback/store';
import { formatCurrency } from '../../../../core/utils';
import { resolveCustomerBalanceForCurrency } from '../../utils/customerBalanceDisplay';

interface Props {
  customer: { id: string; name: string };
  invoiceCurrency: string;
  exchangeRate?: number | undefined;
  exchangeOperator?: 'multiply' | 'divide' | undefined;
}

/**
 * Warning only (never blocks): shown on a credit (آجل) invoice when the selected customer
 * already owes money. Read-only, uses the same balance data as the credit alert card.
 */
export const CreditDebtWarning: React.FC<Props> = ({
  customer,
  invoiceCurrency,
  exchangeRate = 1,
  exchangeOperator,
}) => {
  const { user } = useAuthStore();
  const { showToast } = useFeedbackStore();
  const { data } = useCustomerCreditAlert(customer.id, user?.company_id);
  const warnedFor = useRef<string | null>(null);

  const resolved = useMemo(
    () =>
      data
        ? resolveCustomerBalanceForCurrency({
            baseBalanceSar: data.balance,
            balancesByCurrency: data.balancesByCurrency,
            invoiceCurrency,
            exchangeRate,
            exchangeOperator,
          })
        : null,
    [data, invoiceCurrency, exchangeRate, exchangeOperator]
  );

  // Any currency with a positive balance means the customer owes us (not only the invoice currency).
  const debts = (resolved?.normalizedBalances ?? []).filter(b => b.balance > 0.005);
  const hasDebt = debts.length > 0;
  const amount = debts.map(b => formatCurrency(b.balance, b.currency_code)).join(' + ');

  useEffect(() => {
    if (!hasDebt || warnedFor.current === customer.id) return;
    warnedFor.current = customer.id;
    showToast(`تحذير: ${customer.name} لديه دين سابق بقيمة ${amount}`, 'warning');
  }, [hasDebt, customer.id, customer.name, amount, showToast]);

  if (!hasDebt) return null;
  return (
    <div
      role="alert"
      className="animate-pulse rounded-xl border-2 border-rose-500 bg-rose-50 p-3 text-rose-900 shadow-md dark:border-rose-700 dark:bg-rose-950/40 dark:text-rose-200"
    >
      <div className="flex items-start gap-2">
        <TriangleAlert className="mt-0.5 shrink-0 text-rose-600" size={20} />
        <div className="text-xs font-black leading-relaxed">
          <p>
            تحذير: هذا العميل لديه دين سابق بقيمة{' '}
            <span dir="ltr" className="font-mono">
              {amount}
            </span>
          </p>
          <p className="font-bold opacity-90">
            إضافة فاتورة آجلة جديدة ستزيد مديونيته. تأكد قبل المتابعة.
          </p>
        </div>
      </div>
    </div>
  );
};
