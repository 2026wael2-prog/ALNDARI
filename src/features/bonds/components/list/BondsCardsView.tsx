import React from 'react';
import {
  ArrowDownCircle,
  ArrowUpCircle,
  Calendar,
  Download,
  Eye,
  FileText,
  MessageCircle,
  Printer,
  Trash2,
  User,
  Wallet,
} from 'lucide-react';
import type { Bond } from '../../types';
import { cn, formatCurrency } from '../../../../core/utils';

interface BondsCardsViewProps {
  bonds: Bond[];
  onPreviewBond?: ((bond: Bond) => void) | undefined;
  onPrintBond?: ((bond: Bond) => void) | undefined;
  onWhatsAppShare: (bond: Bond) => void;
  onExport: (bond: Bond) => void;
  onDelete: (id: string, number: string) => void;
}

export const BondsCardsView: React.FC<BondsCardsViewProps> = ({
  bonds,
  onPreviewBond,
  onPrintBond,
  onWhatsAppShare,
  onExport,
  onDelete,
}) => (
  <div className="animate-in fade-in slide-in-from-bottom-2 grid grid-cols-2 gap-2 duration-500 sm:gap-4 lg:grid-cols-3 xl:grid-cols-4">
    {bonds.map(bond => (
      <div
        key={bond.id}
        onClick={() => onPreviewBond?.(bond)}
        className="group relative cursor-pointer overflow-hidden rounded-xl border border-gray-100 bg-[var(--app-surface)] p-2.5 shadow-sm transition-all hover:border-blue-200 hover:shadow-md dark:border-slate-800 dark:hover:border-blue-900/30 sm:rounded-2xl sm:p-4"
      >
        <div
          className={cn(
            'absolute right-0 top-0 -mr-8 -mt-8 h-24 w-24 rounded-full opacity-10 blur-3xl transition-opacity group-hover:opacity-20',
            bond.type === 'receipt' ? 'bg-emerald-500' : 'bg-rose-500'
          )}
        />

        <div className="relative mb-2 flex items-start justify-between gap-1 sm:mb-4">
          <div
            className={cn(
              'shrink-0 rounded-lg border p-1.5 transition-colors sm:rounded-xl sm:p-2',
              bond.type === 'receipt'
                ? 'border-emerald-100 bg-emerald-50 text-emerald-600 dark:border-emerald-800/40 dark:bg-emerald-900/20'
                : 'border-rose-100 bg-rose-50 text-rose-600 dark:border-rose-800/40 dark:bg-rose-900/20'
            )}
          >
            {bond.type === 'receipt' ? (
              <ArrowDownCircle size={16} className="sm:h-5 sm:w-5" />
            ) : (
              <ArrowUpCircle size={16} className="sm:h-5 sm:w-5" />
            )}
          </div>
          <div className="min-w-0 text-left font-mono">
            <span className="mb-0.5 hidden text-[10px] font-bold uppercase text-gray-400 dark:text-slate-500 sm:block">
              المبلغ
            </span>
            <span
              className={cn(
                'block truncate text-xs font-black tracking-tighter sm:text-lg',
                bond.type === 'receipt' ? 'text-emerald-600' : 'text-rose-600'
              )}
            >
              {bond.type === 'receipt' ? '+' : '-'}
              {formatCurrency(bond.amount, bond.currency_code)}
            </span>
          </div>
        </div>

        <div className="relative space-y-1.5 sm:space-y-3">
          <div>
            <span className="mb-0.5 flex items-center gap-1 font-mono text-[10px] font-bold uppercase text-gray-400 dark:text-slate-500">
              <FileText size={10} /> {bond.payment_number}
            </span>
            <h4 className="line-clamp-1 text-[11px] font-bold text-gray-800 dark:text-slate-100 sm:text-xs">
              {bond.description || 'بدون بيان'}
            </h4>
          </div>

          <div className="flex items-center gap-1.5 border-y border-gray-50 py-1.5 dark:border-slate-800/50 sm:gap-2 sm:py-2">
            <div className="flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-slate-100 text-slate-400 dark:bg-slate-800 sm:h-6 sm:w-6">
              <User size={11} />
            </div>
            <span className="truncate text-[11px] font-bold text-gray-600 dark:text-slate-400 sm:text-xs">
              {bond.party_name || bond.account_name}
            </span>
          </div>

          <div
            className="flex items-center justify-between gap-1 pt-0.5 sm:pt-1.5"
            onClick={e => {
              e.stopPropagation();
            }}
          >
            <div className="flex min-w-0 items-center gap-1.5 sm:gap-2">
              <div className="flex items-center gap-0.5 truncate font-mono text-[10px] font-bold text-gray-400 dark:text-slate-500">
                <Calendar size={10} className="hidden shrink-0 sm:inline" />
                {bond.date}
              </div>
              <div className="hidden items-center gap-1 text-[10px] font-bold uppercase text-blue-500 sm:flex">
                <Wallet size={11} />
                {bond.payment_method === 'cash'
                  ? 'نقداً'
                  : bond.payment_method === 'bank'
                    ? 'بنك'
                    : bond.payment_method || 'نقداً'}
              </div>
            </div>
            <div className="flex shrink-0 items-center gap-0.5 sm:gap-1">
              {onPreviewBond && (
                <button
                  type="button"
                  onClick={() => {
                    onPreviewBond(bond);
                  }}
                  className="hidden h-7 w-7 items-center justify-center rounded-lg text-slate-500 hover:bg-blue-50 hover:text-blue-600 dark:hover:bg-blue-900/20 sm:flex"
                  title="معاينة السند"
                >
                  <Eye size={14} />
                </button>
              )}
              <button
                type="button"
                onClick={() => onWhatsAppShare(bond)}
                className="flex h-7 w-7 items-center justify-center rounded-lg bg-emerald-50/70 text-emerald-600 hover:bg-emerald-100 dark:bg-emerald-950/30 dark:text-emerald-400 sm:bg-transparent sm:text-gray-400 sm:hover:text-emerald-500"
                title="إرسال عبر واتساب للعميل"
              >
                <MessageCircle size={13} />
              </button>
              <button
                type="button"
                onClick={() => (onPrintBond ?? onPreviewBond)?.(bond)}
                className="flex h-7 w-7 items-center justify-center rounded-lg bg-indigo-50/70 text-indigo-600 hover:bg-indigo-100 dark:bg-indigo-950/30 dark:text-indigo-400 sm:bg-transparent sm:text-gray-400 sm:hover:text-indigo-500"
                title="طباعة السند الرسمي"
              >
                <Printer size={13} />
              </button>
              <button
                type="button"
                onClick={() => onExport(bond)}
                className="hidden h-7 w-7 items-center justify-center rounded-lg text-gray-400 hover:bg-slate-100 hover:text-slate-700 dark:hover:bg-slate-800 sm:flex"
                title="تصدير إكسل"
              >
                <Download size={14} />
              </button>
              <span className="mx-0.5 hidden h-4 w-px bg-slate-200 dark:bg-slate-700 sm:inline-block" />
              <button
                type="button"
                onClick={() => {
                  onDelete(bond.id, bond.payment_number);
                }}
                className="flex h-7 w-7 items-center justify-center rounded-lg bg-rose-50/60 text-rose-500 hover:bg-rose-100 dark:bg-rose-950/20 sm:bg-transparent sm:text-gray-400 sm:hover:text-rose-500"
                title="حذف"
              >
                <Trash2 size={13} />
              </button>
            </div>
          </div>
        </div>
      </div>
    ))}
  </div>
);
