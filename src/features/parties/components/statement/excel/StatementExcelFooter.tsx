import React from 'react';
import { cn } from '@/core/utils';
import { tafqeet } from '@/core/utils/tafqeet';
import {
  formatClassicBalance,
  formatStatementNumber,
  getCurrencyArabicLabel,
  type CurrencyFooterTotal,
  type ExcelDensityStyles,
} from './statementExcelHelpers';

interface StatementExcelFooterProps {
  totals: CurrencyFooterTotal[];
  density: ExcelDensityStyles;
  gridBorder: string;
}

export const StatementExcelFooter: React.FC<StatementExcelFooterProps> = ({
  totals,
  density,
  gridBorder,
}) => {
  if (totals.length === 0) return null;
  const isMultiCurrency = totals.length > 1;

  return (
    <tfoot className="sticky bottom-0 z-10 border-t-2 border-slate-400 bg-[#f2f1ed] font-bold shadow-[0_-2px_8px_rgba(15,23,42,0.08)] dark:border-slate-600 dark:bg-slate-900">
      {totals.map(ct => {
        const currencyLabel = getCurrencyArabicLabel(ct.currency);
        const balanceStatusLabel =
          ct.closingBalance > 0.005 ? 'مدين' : ct.closingBalance < -0.005 ? 'دائن' : 'متوازن';
        const tafqeetWords = tafqeet(Math.abs(ct.closingBalance), currencyLabel);

        return (
          <React.Fragment key={ct.currency}>
            {/* Row 1: المجموع ( الكلي ) */}
            <tr className={cn('bg-[#eae8e1] dark:bg-slate-800/95', density.footerText)}>
              <td className={cn('no-print py-1.5', gridBorder)} />
              <td
                className={cn(
                  'px-2 py-1.5 text-center font-mono text-[11px] font-extrabold text-slate-600 dark:text-slate-400',
                  gridBorder
                )}
              >
                {isMultiCurrency ? ct.currency : `${ct.count} حركة`}
              </td>
              {/* Total Debit */}
              <td
                dir="ltr"
                className={cn(
                  'whitespace-nowrap px-2.5 py-1.5 text-left font-mono font-black tabular-nums text-rose-700 dark:text-rose-300',
                  gridBorder
                )}
              >
                {formatStatementNumber(ct.debit)}
              </td>
              {/* Total Credit */}
              <td
                dir="ltr"
                className={cn(
                  'whitespace-nowrap px-2.5 py-1.5 text-left font-mono font-black tabular-nums text-emerald-800 dark:text-emerald-300',
                  gridBorder
                )}
              >
                {formatStatementNumber(ct.credit)}
              </td>
              {/* Balance col spacer */}
              <td className={cn('px-2.5 py-1.5', gridBorder)} />
              {/* Label */}
              <td
                colSpan={2}
                className={cn(
                  'px-3 py-1.5 text-center font-black text-rose-800 dark:text-rose-300',
                  gridBorder
                )}
              >
                المجموع ( الكلي ){isMultiCurrency ? ` — ${currencyLabel}` : ''}
              </td>
              {/* Total Quantity */}
              <td
                dir="ltr"
                className={cn(
                  'whitespace-nowrap px-2.5 py-1.5 text-left font-mono font-black tabular-nums text-rose-700 dark:text-rose-300',
                  gridBorder
                )}
              >
                {ct.totalQuantity > 0 ? formatStatementNumber(ct.totalQuantity) : ''}
              </td>
              {/* Unit Price spacer */}
              <td className={cn('px-2 py-1.5', gridBorder)} />
              {/* Total Items Value */}
              <td
                dir="ltr"
                className={cn(
                  'whitespace-nowrap px-2.5 py-1.5 text-left font-mono font-black tabular-nums text-slate-900 dark:text-slate-100',
                  gridBorder
                )}
              >
                {ct.totalItemsValue > 0 ? formatStatementNumber(ct.totalItemsValue) : ''}
              </td>
              <td className={cn('no-print px-2 py-1.5', gridBorder)} />
            </tr>

            {/* Row 2: الرصيد ( الكلي ) */}
            <tr className={cn('bg-[#e3e1da] dark:bg-slate-800', density.footerText)}>
              <td className={cn('no-print py-1.5', gridBorder)} />
              <td className={cn('px-2 py-1.5', gridBorder)} />
              <td
                dir="ltr"
                colSpan={3}
                className={cn(
                  'whitespace-nowrap px-2.5 py-1.5 text-center font-mono font-black tabular-nums',
                  ct.closingBalance > 0.005
                    ? 'text-rose-700 dark:text-rose-300'
                    : ct.closingBalance < -0.005
                      ? 'text-emerald-800 dark:text-emerald-300'
                      : 'text-slate-700 dark:text-slate-200',
                  gridBorder
                )}
              >
                {formatClassicBalance(ct.closingBalance)}
              </td>
              <td
                colSpan={2}
                className={cn(
                  'px-3 py-1.5 text-center font-black text-rose-800 dark:text-rose-300',
                  gridBorder
                )}
              >
                الرصيد ( الكلي ){isMultiCurrency ? ` — ${currencyLabel}` : ''}
              </td>
              <td colSpan={3} className={cn('px-2 py-1.5', gridBorder)} />
              <td
                className={cn(
                  'no-print px-2 py-1.5 text-center text-xs font-black',
                  ct.closingBalance > 0.005
                    ? 'text-rose-700 dark:text-rose-300'
                    : ct.closingBalance < -0.005
                      ? 'text-emerald-800 dark:text-emerald-300'
                      : 'text-slate-600 dark:text-slate-300',
                  gridBorder
                )}
              >
                {balanceStatusLabel}
              </td>
            </tr>

            {/* Row 3: التفقيط (Amount in Arabic Words) */}
            <tr className="bg-[#f8f7f4] dark:bg-slate-900">
              <td
                colSpan={11}
                className={cn(
                  'px-4 py-1.5 text-right text-xs font-extrabold text-rose-700 dark:text-rose-300 sm:text-[13px]',
                  gridBorder
                )}
              >
                الرصيد: [ {balanceStatusLabel} ] فقط {tafqeetWords} لا غير
              </td>
            </tr>
          </React.Fragment>
        );
      })}
    </tfoot>
  );
};
