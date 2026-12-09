import React, { useState, useMemo } from 'react';
import { RotateCcw, Search, X, Plus, Minus } from 'lucide-react';
import {
  formatCurrency,
  parseNumberFlexible,
  ensureLatinDigits,
  sanitizeNumericInput,
} from '../../../../core/utils/currencyUtils';
import type { Invoice, InvoiceItem } from '../../../returns/types';
import { getItemDisplayName } from '../../../returns/utils/returnHelpers';

interface Props {
  invoice: Invoice;
  onReturn: (invoice: Invoice, items: InvoiceItem[]) => void | Promise<void>;
  onCancel: () => void;
  onAlert: (alert: { type: 'success' | 'warning' | 'error'; message: string }) => void;
  isSubmitting?: boolean;
}

const ReturnWizard: React.FC<Props> = ({
  invoice,
  onReturn,
  onCancel,
  onAlert,
  isSubmitting = false,
}) => {
  const [returnItems, setReturnItems] = useState<Record<string, number>>({});
  const [searchTerm, setSearchTerm] = useState('');

  const updateReturnQuantity = (itemId: string, qty: number) => {
    const item = invoice?.invoice_items?.find((i: InvoiceItem) => i.id === itemId);
    const maxQty = Number(item?.quantity) || 0;
    const clamped = Math.min(Math.max(0, qty), maxQty);
    setReturnItems(prev => {
      if (clamped <= 0) {
        const next = { ...prev };
        delete next[itemId];
        return next;
      }
      return { ...prev, [itemId]: clamped };
    });
  };

  const toggleItemSelection = (item: InvoiceItem) => {
    const current = returnItems[item.id] || 0;
    if (current > 0) {
      updateReturnQuantity(item.id, 0);
    } else {
      updateReturnQuantity(item.id, Math.min(1, Number(item.quantity) || 1));
    }
  };

  const toggleSelectAll = () => {
    const invItems = invoice?.invoice_items ?? [];
    if (isFullReturnSelection) {
      setReturnItems({});
      return;
    }
    const next: Record<string, number> = {};
    for (const it of invItems) {
      const maxQ = Number(it.quantity) || 0;
      if (maxQ > 0) next[it.id] = maxQ;
    }
    setReturnItems(next);
  };

  const totalReturnAmount = useMemo(() => {
    if (!invoice) return 0;
    return Object.entries(returnItems).reduce((sum, [itemId, qty]) => {
      const item = invoice.invoice_items?.find((i: InvoiceItem) => i.id === itemId);
      return sum + (item?.unit_price || 0) * qty;
    }, 0);
  }, [returnItems, invoice]);

  const selectedItemsCount = useMemo(
    () => Object.values(returnItems).filter(qty => qty > 0).length,
    [returnItems]
  );
  const totalInvoiceItemsCount = invoice?.invoice_items?.length ?? 0;
  const isFullReturnSelection = useMemo(() => {
    const invItems = invoice?.invoice_items ?? [];
    return (
      invItems.length > 0 &&
      invItems.every(item => (returnItems[item.id] || 0) >= (Number(item.quantity) || 0))
    );
  }, [invoice, returnItems]);

  const handleReturnSubmit = () => {
    if (!invoice || isSubmitting) return;

    const itemsToReturn = Object.entries(returnItems)
      .filter(([_, qty]) => qty > 0)
      .map(([itemId, qty]) => {
        const item = invoice.invoice_items?.find((i: InvoiceItem) => i.id === itemId);
        return {
          ...item,
          quantity: qty,
          returnQuantity: qty,
          unitPrice: item?.unit_price || 0,
          total: (item?.unit_price || 0) * qty,
        };
      });

    if (itemsToReturn.length === 0) {
      onAlert({ type: 'warning', message: 'يرجى اختيار أصناف للإرجاع' });
      return;
    }

    const invalidItems = itemsToReturn.filter(item => {
      const originalItem = invoice.invoice_items?.find((i: InvoiceItem) => i.id === item.id);
      return (item.returnQuantity || 0) > (originalItem?.quantity || 0);
    });

    if (invalidItems.length > 0) {
      onAlert({ type: 'warning', message: 'تحذير: تجاوزت الكمية المتاحة للإرجاع!' });
      return;
    } else {
      onAlert({ type: 'success', message: 'جاري إنشاء مرتجع...' });
    }

    onReturn(invoice, itemsToReturn as unknown as InvoiceItem[]);
  };

  const invoiceCurrency = invoice.currency_code ?? 'SAR';
  const invoiceItems = invoice.invoice_items ?? [];

  const filteredItems = useMemo(() => {
    const q = searchTerm.trim().toLowerCase();
    if (!q) return invoiceItems;
    return invoiceItems.filter(item => {
      const name = getItemDisplayName(item).toLowerCase();
      const partNo = (item.product?.part_number || '').toLowerCase();
      const sku = (item.product?.sku || '').toLowerCase();
      return name.includes(q) || partNo.includes(q) || sku.includes(q);
    });
  }, [invoiceItems, searchTerm]);

  const selectedList = useMemo(
    () =>
      invoiceItems
        .filter(it => (returnItems[it.id] || 0) > 0)
        .map(it => ({ item: it, qty: returnItems[it.id] || 0 })),
    [invoiceItems, returnItems]
  );

  return (
    <div className="flex flex-col gap-2.5">
      {/* Compact single-line return header + search + select-all */}
      <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-rose-200 bg-rose-50/80 px-3 py-2 dark:border-rose-800/70 dark:bg-rose-900/20">
        <div className="flex items-center gap-2 text-rose-700 dark:text-rose-300">
          <RotateCcw size={16} className="shrink-0" />
          <span className="text-xs font-black">
            اختر مادة أو أكثر للإرجاع (فاتورة #{invoice.invoice_number || ''})
          </span>
          <span className="hidden text-[11px] font-bold text-slate-600 dark:text-slate-300 sm:inline">
            • {invoice.party?.name || (invoice as unknown as { parties?: { name?: string } }).parties?.name || 'عميل نقدي'}
          </span>
        </div>
        <div className="flex items-center gap-1.5">
          {invoiceItems.length > 3 && (
            <div className="relative">
              <Search size={13} className="pointer-events-none absolute right-2 top-1/2 -translate-y-1/2 text-slate-400" />
              <input
                type="text"
                value={searchTerm}
                onChange={e => setSearchTerm(e.target.value)}
                placeholder="بحث في أصناف الفاتورة..."
                className="w-40 rounded-lg border border-rose-200 bg-white py-1 pl-6 pr-7 text-[11px] font-bold text-slate-800 focus:border-rose-500 focus:outline-none dark:border-slate-600 dark:bg-slate-800 dark:text-slate-100 sm:w-52"
              />
              {searchTerm && (
                <button
                  type="button"
                  onClick={() => setSearchTerm('')}
                  aria-label="مسح البحث"
                  className="absolute left-1.5 top-1/2 -translate-y-1/2 text-slate-400 hover:text-rose-600"
                >
                  <X size={12} />
                </button>
              )}
            </div>
          )}
          <button
            type="button"
            onClick={toggleSelectAll}
            className="rounded-lg border border-rose-300 bg-white px-2.5 py-1 text-[11px] font-bold text-rose-700 transition-colors hover:bg-rose-100 dark:border-rose-700 dark:bg-slate-800 dark:text-rose-300"
          >
            {isFullReturnSelection ? 'إلغاء تحديد الكل' : 'تحديد الكل'}
          </button>
        </div>
      </div>

      {/* Spacious high-density multi-select products table */}
      <div className="overflow-hidden rounded-xl border border-rose-200/80 bg-[var(--app-surface)] dark:border-rose-900/50">
        <div className="custom-scrollbar max-h-[52vh] min-h-[260px] overflow-auto">
          <table className="w-full min-w-[560px] border-collapse text-right text-xs">
            <thead className="sticky top-0 z-10 border-b border-rose-200/80 bg-rose-50/95 text-[11px] font-bold text-rose-800 backdrop-blur-xs dark:border-rose-900/60 dark:bg-slate-800 dark:text-rose-300">
              <tr>
                <th className="w-10 px-2 py-2 text-center">
                  <input
                    type="checkbox"
                    checked={isFullReturnSelection}
                    onChange={toggleSelectAll}
                    aria-label="تحديد جميع الأصناف"
                    className="h-4 w-4 cursor-pointer rounded border-rose-300 text-rose-600 focus:ring-rose-500"
                  />
                </th>
                <th className="px-2.5 py-2">الصنف</th>
                <th className="w-16 px-2 py-2 text-center">المباع</th>
                <th className="w-24 px-2 py-2 text-left">السعر</th>
                <th className="w-44 px-2.5 py-2 text-center">كمية الإرجاع</th>
                <th className="w-28 px-2.5 py-2 text-left">قيمة الإرجاع</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-100 dark:divide-slate-800">
              {filteredItems.map((item: InvoiceItem) => {
                const currentQty = returnItems[item.id] || 0;
                const isSelected = currentQty > 0;
                const maxQty = Number(item.quantity) || 0;
                return (
                  <tr
                    key={item.id}
                    className={
                      isSelected
                        ? 'bg-rose-50/60 dark:bg-rose-950/25'
                        : 'hover:bg-slate-50/80 dark:hover:bg-slate-800/40'
                    }
                  >
                    <td className="px-2 py-2 text-center">
                      <input
                        type="checkbox"
                        checked={isSelected}
                        onChange={() => toggleItemSelection(item)}
                        aria-label={`تحديد ${getItemDisplayName(item)}`}
                        className="h-4 w-4 cursor-pointer rounded border-slate-300 text-rose-600 focus:ring-rose-500"
                      />
                    </td>
                    <td
                      className="cursor-pointer px-2.5 py-2"
                      onClick={() => toggleItemSelection(item)}
                    >
                      <p className="text-xs font-bold text-slate-900 dark:text-slate-100">
                        {getItemDisplayName(item)}
                      </p>
                      {(item.product?.part_number || item.product?.sku) && (
                        <span className="font-mono text-[10px] text-slate-400" dir="ltr">
                          {item.product.part_number || item.product.sku}
                        </span>
                      )}
                    </td>
                    <td className="px-2 py-2 text-center font-mono text-xs font-bold text-slate-700 dark:text-slate-300" dir="ltr">
                      {ensureLatinDigits(maxQty)}
                    </td>
                    <td className="px-2 py-2 text-left font-mono text-xs font-bold text-slate-700 dark:text-slate-300" dir="ltr">
                      {formatCurrency(item.unit_price, invoiceCurrency)}
                    </td>
                    <td className="px-2.5 py-2">
                      <div className="flex items-center justify-center gap-1">
                        <button
                          type="button"
                          onClick={() => updateReturnQuantity(item.id, currentQty - 1)}
                          disabled={currentQty <= 0}
                          aria-label="إنقاص الكمية"
                          className="flex h-6 w-6 items-center justify-center rounded border border-slate-200 bg-slate-100 text-slate-600 hover:bg-rose-50 hover:text-rose-700 disabled:opacity-35 dark:border-slate-600 dark:bg-slate-800 dark:text-slate-300"
                        >
                          <Minus size={12} />
                        </button>
                        <input
                          type="text"
                          inputMode="decimal"
                          dir="ltr"
                          placeholder="0"
                          value={currentQty > 0 ? ensureLatinDigits(currentQty) : ''}
                          onChange={e => {
                            const sanitized = sanitizeNumericInput(e.target.value);
                            if (sanitized === '') {
                              updateReturnQuantity(item.id, 0);
                              return;
                            }
                            const parsed = parseNumberFlexible(sanitized);
                            updateReturnQuantity(item.id, Number.isNaN(parsed) ? 0 : parsed);
                          }}
                          className="w-14 rounded-lg border border-slate-300 bg-white px-1.5 py-1 text-center font-mono text-xs font-bold focus:border-rose-500 focus:outline-none focus:ring-2 focus:ring-rose-200 dark:border-slate-600 dark:bg-slate-700 dark:text-white"
                        />
                        <button
                          type="button"
                          onClick={() => updateReturnQuantity(item.id, currentQty + 1)}
                          disabled={currentQty >= maxQty}
                          aria-label="زيادة الكمية"
                          className="flex h-6 w-6 items-center justify-center rounded border border-slate-200 bg-slate-100 text-slate-600 hover:bg-rose-50 hover:text-rose-700 disabled:opacity-35 dark:border-slate-600 dark:bg-slate-800 dark:text-slate-300"
                        >
                          <Plus size={12} />
                        </button>
                        <button
                          type="button"
                          onClick={() => updateReturnQuantity(item.id, isSelected ? 0 : maxQty)}
                          className="rounded-md border border-slate-200 bg-slate-100 px-1.5 py-1 text-[10px] font-bold text-slate-600 transition-colors hover:border-rose-300 hover:bg-rose-50 hover:text-rose-700 dark:border-slate-600 dark:bg-slate-800 dark:text-slate-300"
                          title={isSelected ? 'تصفير الكمية' : 'إرجاع كامل كمية هذا الصنف'}
                        >
                          {isSelected ? 'مسح' : 'الكل'}
                        </button>
                      </div>
                    </td>
                    <td className="px-2.5 py-2 text-left font-mono text-xs font-bold text-rose-600 dark:text-rose-400" dir="ltr">
                      {currentQty > 0
                        ? formatCurrency(currentQty * item.unit_price, invoiceCurrency)
                        : '—'}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      </div>

      {/* Selected items pills strip for instant multi-item review */}
      {selectedList.length > 0 && (
        <div className="flex flex-wrap items-center gap-1.5 rounded-lg border border-rose-200/70 bg-white/80 px-2.5 py-1.5 dark:border-rose-900/40 dark:bg-slate-900/40">
          <span className="text-[11px] font-bold text-rose-700 dark:text-rose-400">
            المواد المحددة ({ensureLatinDigits(selectedList.length)}):
          </span>
          {selectedList.map(({ item, qty }) => (
            <span
              key={item.id}
              className="inline-flex items-center gap-1 rounded-md border border-rose-200 bg-rose-50 px-2 py-0.5 text-[11px] font-bold text-rose-800 dark:border-rose-800 dark:bg-rose-950/50 dark:text-rose-200"
            >
              <span className="max-w-[140px] truncate">{getItemDisplayName(item)}</span>
              <span className="font-mono text-[10px]" dir="ltr">
                ×{ensureLatinDigits(qty)}
              </span>
              <button
                type="button"
                onClick={() => updateReturnQuantity(item.id, 0)}
                aria-label={`إزالة ${getItemDisplayName(item)}`}
                className="text-rose-500 hover:text-rose-800 dark:hover:text-white"
              >
                <X size={11} />
              </button>
            </span>
          ))}
        </div>
      )}

      {/* Compact sticky summary & action bar */}
      <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-rose-200 bg-rose-50/60 px-3 py-2.5 dark:border-rose-800/70 dark:bg-rose-900/15">
        <div className="flex flex-col">
          <div className="flex items-center gap-2">
            <span className="text-xs font-bold text-rose-700 dark:text-rose-400">إجمالي الإرجاع:</span>
            <span className="font-mono text-lg font-black text-rose-600 dark:text-rose-400" dir="ltr">
              {formatCurrency(totalReturnAmount, invoiceCurrency)}
            </span>
          </div>
          {selectedItemsCount > 0 && (
            <span className="text-[11px] font-bold text-slate-600 dark:text-slate-300">
              سيتم إرجاع {ensureLatinDigits(selectedItemsCount)} من أصل{' '}
              {ensureLatinDigits(totalInvoiceItemsCount)} صنف (
              {isFullReturnSelection ? 'إرجاع كامل للفاتورة' : 'إرجاع جزئي'})
            </span>
          )}
        </div>

        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={onCancel}
            disabled={isSubmitting}
            className="rounded-lg bg-slate-200 px-4 py-2 text-xs font-bold text-slate-700 transition-colors hover:bg-slate-300 disabled:opacity-50 dark:bg-slate-700 dark:text-slate-200 dark:hover:bg-slate-600"
          >
            إلغاء
          </button>
          <button
            type="button"
            onClick={handleReturnSubmit}
            disabled={isSubmitting || selectedItemsCount === 0}
            className="flex items-center justify-center gap-1.5 rounded-lg bg-rose-600 px-5 py-2 text-xs font-bold text-white shadow-xs transition-colors hover:bg-rose-500 disabled:opacity-50"
          >
            <RotateCcw size={15} className={isSubmitting ? 'animate-spin' : ''} />
            <span>{isSubmitting ? 'جاري تنفيذ الإرجاع...' : 'تأكيد الإرجاع'}</span>
          </button>
        </div>
      </div>
    </div>
  );
};

export default ReturnWizard;
