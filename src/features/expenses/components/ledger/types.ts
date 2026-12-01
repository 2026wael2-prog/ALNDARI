import type { DatePreset } from '@/core/types/invoiceSearch';

export type AccountFilterType = 'all' | 'expense' | 'employee' | 'rent' | 'cash';

export interface LedgerMetrics {
  totalDebit: number;
  totalCredit: number;
  closingBalance: number;
  closingForeignBalance: number | undefined;
  totalDebitForeign?: number | undefined;
  totalCreditForeign?: number | undefined;
  openingBalance?: number | undefined;
  openingForeignBalance?: number | undefined;
  count: number;
}

export const isRentLedgerAccount = (code?: string | null, name?: string | null): boolean => {
  const c = (code ?? '').toUpperCase();
  const n = name ?? '';
  return (
    c.startsWith('240') ||
    c === 'MZ-121556' ||
    c === 'MZ-1211209' ||
    n.includes('إيجار') ||
    n.includes('ايجار') ||
    n.includes('أجار') ||
    n.includes('اجار')
  );
};

export const DATE_PRESETS: Array<{ id: DatePreset; label: string }> = [
  { id: 'today', label: 'اليوم' },
  { id: 'this_week', label: 'آخر 7 أيام' },
  { id: 'this_month', label: 'هذا الشهر' },
  { id: 'last_month', label: 'الشهر الماضي' },
  { id: 'all', label: 'كل الفترات' },
  { id: 'custom', label: 'مخصص' },
];
