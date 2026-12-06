import type { FC, MouseEvent } from 'react';
import { ArrowLeftRight, Calendar, Edit, Eye, FileSpreadsheet, Package, Trash2, User } from 'lucide-react';
import type { InvoiceListItem } from '../../types';
import { getStatusLabel } from './InvoiceStatusBadge';
import { cn, formatCurrency } from '../../../../core/utils';
import { CardActionsMenu } from '../../../../ui/common/CardActionsMenu';

interface SalesCardsGridProps {
  data: InvoiceListItem[];
  isDeleting: boolean;
  onViewDetails: (id: string) => void;
  onEditInvoice?: ((id: string) => void) | undefined;
  onShareExcel: (e: MouseEvent, row: InvoiceListItem) => void;
  onDelete: (e: MouseEvent, row: InvoiceListItem) => void;
}

interface SalesCardTone {
  bar: string;
  border: string;
  payBadge: string;
  payLabel: string;
  amountCls: string;
}

const getSalesCardTone = (row: InvoiceListItem): SalesCardTone => {
  if (row.type === 'sale_return') {
    return {
      bar: 'from-rose-600 via-red-500 to-orange-500',
      border: 'border-rose-200/80 hover:border-rose-400 dark:border-rose-900/50',
      payBadge: 'bg-rose-100 text-rose-800 dark:bg-rose-950/60 dark:text-rose-300',
      payLabel: 'مرتجع',
      amountCls: 'text-rose-700 dark:text-rose-400',
    };
  }
  if (row.paymentMethod === 'credit') {
    return {
      bar: 'from-red-600 via-rose-500 to-pink-500',
      border: 'border-rose-200/80 hover:border-rose-400 dark:border-rose-900/50',
      payBadge: 'bg-rose-100 text-rose-800 dark:bg-rose-950/60 dark:text-rose-300',
      payLabel: 'آجل',
      amountCls: 'text-emerald-700 dark:text-emerald-400',
    };
  }
  return {
    bar: 'from-emerald-500 via-teal-500 to-blue-500',
    border: 'border-emerald-200/80 hover:border-emerald-400 dark:border-emerald-900/50',
    payBadge: 'bg-emerald-100 text-emerald-800 dark:bg-emerald-950/60 dark:text-emerald-300',
    payLabel: 'نقدي',
    amountCls: 'text-emerald-700 dark:text-emerald-400',
  };
};

const SalesCardBody: FC<{ row: InvoiceListItem; tone: SalesCardTone }> = ({ row, tone }) => {
  const status = getStatusLabel(row.status);
  const showBase = row.currencyCode !== '' && row.currencyCode !== 'SAR' && Math.abs(row.baseTotal - row.total) > 0.01;
  return (
    <div className="flex flex-1 flex-col gap-1.5 p-2 sm:p-3">
      <div className="flex items-center justify-between gap-1">
        <span dir="ltr" className="inline-flex items-center gap-0.5 truncate font-mono text-[10px] font-black text-blue-700 dark:text-blue-400 sm:text-xs">
          {row.type === 'sale_return' && <ArrowLeftRight size={10} className="text-rose-500" />}
          #{row.invoiceNumber}
        </span>
        <span className={cn('shrink-0 rounded-md px-1.5 py-0.5 text-[10px] font-black', tone.payBadge)}>
          {tone.payLabel}
        </span>
      </div>
      <div className="flex items-center gap-1 text-slate-900 dark:text-white">
        <User size={11} className="hidden shrink-0 text-slate-400 sm:inline" />
        <h4 className="line-clamp-1 text-[11px] font-extrabold sm:text-[13px]">{row.customerName}</h4>
      </div>
      <div className="flex flex-wrap items-center justify-between gap-1">
        <span className={cn('rounded-md px-1.5 py-0.5 text-[10px] font-extrabold', status.cls)}>{status.label}</span>
        <span className="inline-flex items-center gap-0.5 font-mono text-[10px] font-bold text-slate-500 dark:text-slate-400">
          <Package size={10} className="hidden sm:inline" />
          {row.itemCount}
        </span>
      </div>
      <div className="mt-auto pt-1">
        <div dir="ltr" className={cn('truncate text-right font-mono text-xs font-black sm:text-base', tone.amountCls)}>
          {formatCurrency(row.total, row.currencyCode !== '' ? row.currencyCode : 'SAR')}
        </div>
        {showBase && (
          <div dir="ltr" className="truncate text-right font-mono text-[10px] font-bold text-blue-600 dark:text-blue-400">
            ≈ {formatCurrency(row.baseTotal, 'SAR')}
          </div>
        )}
      </div>
    </div>
  );
};

const SalesCardFooter: FC<{
  row: InvoiceListItem;
  isDeleting: boolean;
  onViewDetails: (id: string) => void;
  onEditInvoice?: ((id: string) => void) | undefined;
  onShareExcel: (e: MouseEvent, row: InvoiceListItem) => void;
  onDelete: (e: MouseEvent, row: InvoiceListItem) => void;
}> = ({ row, isDeleting, onViewDetails, onEditInvoice, onShareExcel, onDelete }) => {
  const isInternal = row.invoiceNumber.endsWith('-INT');
  const canEdit = onEditInvoice !== undefined && !isInternal && row.type === 'sale' && row.status !== 'void';
  return (
    <div
      className="flex items-center justify-between gap-1 border-t border-[var(--app-border)]/70 bg-slate-50/70 px-1.5 py-1.5 dark:bg-slate-900/50 sm:px-3"
      onClick={e => { e.stopPropagation(); }}
    >
      <span className="inline-flex items-center gap-0.5 truncate font-mono text-[10px] font-bold text-slate-500 dark:text-slate-400">
        <Calendar size={10} className="hidden sm:inline" />
        {row.date}
      </span>
      <div data-card-actions="" className="flex shrink-0 items-center gap-0.5 sm:gap-1">
        <CardActionsMenu title={`#${row.invoiceNumber}`} actions={[
          ...(canEdit ? [{ label: 'تعديل', icon: <Edit size={16} />, onClick: () => { onEditInvoice(row.id); } }] : []),
          { label: 'معاينة', icon: <Eye size={16} />, onClick: () => { onViewDetails(row.id); } },
          { label: 'مشاركة Excel', icon: <FileSpreadsheet size={16} />, onClick: (e: MouseEvent<HTMLButtonElement>) => { onShareExcel(e, row); } },
          ...(!isInternal ? [{ label: 'حذف', icon: <Trash2 size={16} />, danger: true, disabled: isDeleting, onClick: (e: MouseEvent<HTMLButtonElement>) => { onDelete(e, row); } }] : []),
        ]} />
        <button type="button" onClick={e => { onShareExcel(e, row); }} title="مشاركة Excel" className="hidden rounded-md p-1 text-emerald-600 hover:bg-emerald-50 dark:text-emerald-400 sm:inline-flex">
          <FileSpreadsheet size={13} />
        </button>
        {canEdit && (
          <button type="button" onClick={() => { onEditInvoice(row.id); }} title="تعديل" className="rounded-md p-1 text-amber-600 hover:bg-amber-50 dark:text-amber-400">
            <Edit size={12} />
          </button>
        )}
        <button type="button" onClick={() => { onViewDetails(row.id); }} title="معاينة" className="rounded-md p-1 text-blue-600 hover:bg-blue-50 dark:text-blue-400">
          <Eye size={12} />
        </button>
        {!isInternal && (
          <button type="button" disabled={isDeleting} onClick={e => { onDelete(e, row); }} title="حذف" className="rounded-md p-1 text-rose-600 hover:bg-rose-50 disabled:opacity-40 dark:text-rose-400">
            <Trash2 size={12} />
          </button>
        )}
      </div>
    </div>
  );
};

const SalesInvoiceCard: FC<{
  row: InvoiceListItem;
  isDeleting: boolean;
  onViewDetails: (id: string) => void;
  onEditInvoice?: ((id: string) => void) | undefined;
  onShareExcel: (e: MouseEvent, row: InvoiceListItem) => void;
  onDelete: (e: MouseEvent, row: InvoiceListItem) => void;
}> = ({ row, isDeleting, onViewDetails, onEditInvoice, onShareExcel, onDelete }) => {
  const tone = getSalesCardTone(row);
  return (
    <div
      role="button"
      tabIndex={0}
      onClick={() => { onViewDetails(row.id); }}
      onKeyDown={e => {
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          onViewDetails(row.id);
        }
      }}
      className={cn(
        'group flex cursor-pointer flex-col justify-between overflow-hidden rounded-xl border bg-[var(--app-surface)] shadow-xs transition-all hover:-translate-y-0.5 hover:shadow-md',
        tone.border
      )}
    >
      <div className={`h-1.5 w-full bg-gradient-to-l ${tone.bar}`} />
      <SalesCardBody row={row} tone={tone} />
      <SalesCardFooter
        row={row}
        isDeleting={isDeleting}
        onViewDetails={onViewDetails}
        onEditInvoice={onEditInvoice}
        onShareExcel={onShareExcel}
        onDelete={onDelete}
      />
    </div>
  );
};

export const SalesCardsGrid: FC<SalesCardsGridProps> = ({
  data,
  isDeleting,
  onViewDetails,
  onEditInvoice,
  onShareExcel,
  onDelete,
}) => (
  <div className="grid grid-cols-2 sm:grid-cols-3 gap-1.5 p-1.5 sm:gap-3 sm:p-2.5">
    {data.map(row => (
      <SalesInvoiceCard
        key={row.id}
        row={row}
        isDeleting={isDeleting}
        onViewDetails={onViewDetails}
        onEditInvoice={onEditInvoice}
        onShareExcel={onShareExcel}
        onDelete={onDelete}
      />
    ))}
  </div>
);

export default SalesCardsGrid;
