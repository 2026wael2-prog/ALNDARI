import React from 'react';
import { formatCurrency, cn } from '../../../../core/utils';
import { tafqeet } from '../../../../core/utils/tafqeet';
import { Wallet, TrendingUp, TrendingDown, Coins } from 'lucide-react';
import type { StatementMovement } from '../../service';
import type { PartyType } from '../../types';
import { summarizeStatementByCurrency } from '../../utils/statementOrdering';

interface StatementSummaryCardsProps {
  movements: StatementMovement[];
  /** Full chronological movements for the selected period so closing balance & tafqeet remain exact even under settlement filters. */
  allMovements?: StatementMovement[] | undefined;
  partyType?: PartyType | undefined;
  activeCurrency?: string;
  /** When true, `movements` are ordered newest-first so finalBalance comes from the first row per currency. */
  isNewestFirst?: boolean | undefined;
}

/** اسم العملة كما يُطبع في التفقيط — خارج المكوّن كي لا يرفع تعقيده. */
const currencyLabel = (code: string): string => {
  if (code === 'YER') return 'ريال يمني';
  if (code === 'USD') return 'دولار أمريكي';
  return 'ريال سعودي';
};

export const StatementSummaryCards: React.FC<StatementSummaryCardsProps> = ({
  movements,
  allMovements,
  partyType = 'customer',
  activeCurrency = 'ALL',
  isNewestFirst = false,
}) => {
  if (!movements || movements.length === 0) return null;

  // Group latest balance per currency accurately regardless of display order
  const currencySummaries = React.useMemo(() => {
    const all = summarizeStatementByCurrency(
      movements,
      isNewestFirst ? 'newest_first' : 'chronological'
    );

    if (Array.isArray(allMovements) && allMovements.length > 0) {
      const canonicalClosing = new Map<string, number>();
      for (const m of allMovements) {
        const code = (m.currency || 'SAR').trim().toUpperCase();
        canonicalClosing.set(code, Math.round((m.balance ?? 0) * 100) / 100);
      }
      for (const item of all) {
        const exactClosing = canonicalClosing.get(item.currency);
        if (exactClosing !== undefined) {
          item.finalBalance = exactClosing;
        }
      }
    }

    if (activeCurrency !== 'ALL') {
      const single = all.find(item => item.currency === activeCurrency.toUpperCase());
      return single ? [single] : all;
    }

    return all;
  }, [movements, allMovements, activeCurrency, isNewestFirst]);

  const isSupplier = partyType === 'supplier';

  return (
    <div className="space-y-4">
      {currencySummaries.map(item => {
        const finalBalance = item.finalBalance;
        const absBalance = Math.abs(finalBalance);
        const isPositive = finalBalance > 0;
        const isNegative = finalBalance < 0;

        const statusText = isSupplier
          ? isPositive
            ? 'مستحق للمورد (له)'
            : isNegative
              ? 'دفعة مقدمة للمورد (عليه)'
              : 'الرصيد مصفر'
          : isPositive
            ? 'رصيد مستحق على العميل (مدين)'
            : isNegative
              ? 'رصيد دائن لصالح العميل (له)'
              : 'الرصيد مصفر';

        const isOwed = isSupplier ? isPositive : !isPositive && finalBalance !== 0;

        return (
          <div
            key={item.currency}
            className="group relative overflow-hidden rounded-xl border border-slate-200 bg-[var(--app-surface)] p-2 shadow-sm dark:border-slate-800 sm:rounded-2xl sm:p-3 md:p-5"
          >
            {/* Background Accent */}
            <div className="no-print absolute right-0 top-0 -mr-16 -mt-16 hidden h-32 w-32 rounded-full bg-blue-500/5 blur-3xl transition-colors group-hover:bg-blue-500/10 md:block" />

            {/* Mobile Ultra-Compact 3-Box Strip + Inline Status/Tafqeet */}
            <div className="space-y-1.5 md:hidden">
              <div className="grid grid-cols-3 gap-1">
                <div className="min-w-0 rounded-lg border border-emerald-200/60 bg-emerald-50/50 p-1.5 text-center dark:border-emerald-900/40 dark:bg-emerald-950/20">
                  <span className="block truncate text-[10px] font-bold text-emerald-700 dark:text-emerald-400">
                    إجمالي المدين
                  </span>
                  <strong dir="ltr" className="mt-0.5 block truncate font-mono text-[11px] font-black text-emerald-700 dark:text-emerald-300">
                    {formatCurrency(item.totalDebit, item.currency)}
                  </strong>
                </div>

                <div className="min-w-0 rounded-lg border border-rose-200/60 bg-rose-50/50 p-1.5 text-center dark:border-rose-900/40 dark:bg-rose-950/20">
                  <span className="block truncate text-[10px] font-bold text-rose-700 dark:text-rose-400">
                    إجمالي الدائن
                  </span>
                  <strong dir="ltr" className="mt-0.5 block truncate font-mono text-[11px] font-black text-rose-700 dark:text-rose-300">
                    {formatCurrency(item.totalCredit, item.currency)}
                  </strong>
                </div>

                <div className="min-w-0 rounded-lg border border-blue-200/70 bg-blue-50/60 p-1.5 text-center dark:border-blue-900/40 dark:bg-blue-950/30">
                  <span className="block truncate text-[10px] font-bold text-blue-700 dark:text-blue-400">
                    الصافي ({item.currency})
                  </span>
                  <strong
                    dir="ltr"
                    className={cn(
                      'mt-0.5 block truncate font-mono text-[11px] font-black',
                      finalBalance === 0
                        ? 'text-slate-800 dark:text-slate-100'
                        : isOwed
                          ? 'text-rose-600 dark:text-rose-400'
                          : 'text-emerald-600 dark:text-emerald-400'
                    )}
                  >
                    {formatCurrency(finalBalance, item.currency)}
                  </strong>
                </div>
              </div>

              <div className="flex items-center justify-between gap-1.5 rounded-lg border border-blue-100 bg-blue-50/40 px-2 py-1 text-[10px] dark:border-blue-900/40 dark:bg-blue-950/20">
                <span className="min-w-0 truncate font-bold text-slate-700 dark:text-slate-200">
                  {finalBalance === 0
                    ? 'الرصيد مصفر حالياً'
                    : `فقط ${tafqeet(absBalance, currencyLabel(item.currency))} لا غير.`}
                </span>
                <span
                  className={cn(
                    'shrink-0 whitespace-nowrap rounded-full border px-1.5 py-0.5 text-[10px] font-bold',
                    finalBalance === 0
                      ? 'border-slate-200 bg-slate-50 text-slate-700 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-300'
                      : isOwed
                        ? 'border-rose-200 bg-rose-50 text-rose-700 dark:border-rose-800/60 dark:bg-rose-950/40 dark:text-rose-300'
                        : 'border-emerald-200 bg-emerald-50 text-emerald-700 dark:border-emerald-800/60 dark:bg-emerald-950/40 dark:text-emerald-300'
                  )}
                >
                  {statusText}
                </span>
              </div>
            </div>

            {/* Desktop Full 3-Column Financial Summary */}
            <div className="relative hidden grid-cols-3 items-center gap-6 md:grid">
              {/* Status Indicator & Movement Totals */}
              <div className="space-y-3 md:col-span-1">
                <div className="space-y-1">
                  <h3 className="flex items-center gap-2 text-[10px] font-bold uppercase tracking-[0.15em] text-blue-600 dark:text-blue-400">
                    <Wallet size={14} />
                    الخلاصة المالية ({item.currency})
                  </h3>
                  <div className="flex items-center gap-3 text-xs font-medium text-slate-500 dark:text-slate-400">
                    <span>
                      إجمالي المدين:{' '}
                      <strong className="font-mono text-emerald-600" dir="ltr">
                        {formatCurrency(item.totalDebit, item.currency)}
                      </strong>
                    </span>
                    <span>•</span>
                    <span>
                      إجمالي الدائن:{' '}
                      <strong className="font-mono text-rose-600" dir="ltr">
                        {formatCurrency(item.totalCredit, item.currency)}
                      </strong>
                    </span>
                  </div>
                </div>

                <div
                  className={cn(
                    'inline-flex items-center gap-2 rounded-full border px-3.5 py-1.5 text-xs font-bold tracking-tight shadow-sm',
                    finalBalance === 0
                      ? 'border-slate-200 bg-slate-50 text-slate-700 dark:border-slate-700 dark:bg-slate-800/60 dark:text-slate-300'
                      : isOwed
                        ? 'border-rose-200 bg-rose-50 text-rose-700 dark:border-rose-800/60 dark:bg-rose-950/40 dark:text-rose-300'
                        : 'border-emerald-200 bg-emerald-50 text-emerald-700 dark:border-emerald-800/60 dark:bg-emerald-950/40 dark:text-emerald-300'
                  )}
                >
                  {finalBalance > 0 ? (
                    <TrendingUp size={14} className="no-print" />
                  ) : finalBalance < 0 ? (
                    <TrendingDown size={14} className="no-print" />
                  ) : (
                    <Coins size={14} className="no-print text-slate-500" />
                  )}
                  {statusText}
                </div>
              </div>

              {/* Net Balance Amount */}
              <div className="flex flex-col items-center justify-center rounded-xl border border-slate-200/70 bg-slate-50 p-4 text-center shadow-inner dark:border-slate-800 dark:bg-slate-800/60 md:col-span-1">
                <span className="mb-0.5 text-[10px] font-bold uppercase tracking-wider text-slate-500 dark:text-slate-400">
                  صافي الرصيد ({item.currency})
                </span>
                <span
                  dir="ltr"
                  className={cn(
                    'screen:max-md:text-xl font-mono text-2xl font-bold tracking-tight',
                    finalBalance === 0
                      ? 'text-slate-800 dark:text-slate-100'
                      : isOwed
                        ? 'text-rose-600 dark:text-rose-400'
                        : 'text-emerald-600 dark:text-emerald-400'
                  )}
                >
                  {formatCurrency(finalBalance, item.currency)}
                </span>
              </div>

              {/* Tafqeet in Arabic */}
              <div className="space-y-2 md:col-span-1">
                <div className="flex items-center gap-2">
                  <div className="no-print h-1.5 w-1.5 rounded-full bg-blue-500" />
                  <span className="text-[10px] font-bold uppercase tracking-wider text-slate-500 dark:text-slate-400">
                    التفقيط المالي باللغة العربية
                  </span>
                </div>
                <div className="screen:max-md:p-2.5 rounded-xl border border-blue-100 bg-blue-50/50 p-3.5 dark:border-blue-900/40 dark:bg-blue-950/20">
                  <p className="text-xs font-bold leading-relaxed text-slate-800 dark:text-slate-100">
                    {finalBalance === 0
                      ? 'الرصيد مصفر حالياً'
                      : `فقط ${tafqeet(absBalance, currencyLabel(item.currency))} لا غير.`}
                  </p>
                </div>
              </div>
            </div>
          </div>
        );
      })}
    </div>
  );
};
