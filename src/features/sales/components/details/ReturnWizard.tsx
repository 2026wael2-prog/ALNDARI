import React, { useState, useMemo } from 'react';
import { RotateCcw } from 'lucide-react';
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

  const updateReturnQuantity = (itemId: string, qty: number) => {
    const item = invoice?.invoice_items?.find((i: InvoiceItem) => i.id === itemId);
    const maxQty = item?.quantity || 0;
    setReturnItems(prev => ({
      ...prev,
      [itemId]: Math.min(Math.max(0, qty), maxQty),
    }));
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

  return (
    <div className="flex flex-col gap-2.5">
      {/* Compact single-line return header */}
      <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-rose-200 bg-rose-50/80 px-3 py-2 dark:border-rose-800/70 dark:bg-rose-900/20">
        <div className="flex items-center gap-2 text-rose-700 dark:text-rose-300">
          <RotateCcw size={16} className="shrink-0" />
          <span className="text-xs font-black">
            اختيار الأصناف للإرجاع (بنفس سعر الفاتورة #{invoice.invoice_number || ''})
          </span>
        </div>
        <span className="text-[11px] font-bold text-slate-600 dark:text-slate-300">
          {invoice.party?.name || (invoice as unknown as { parties?: { name?: string } }).parties?.name || 'عميل نقدي'}
          {' • '}
          {ensureLatinDigits(totalInvoiceItemsCount)} صنف
        </span>
      </div>

      {/* Spacious high-density products table */}
      <div className="overflow-hidden rounded-xl border border-rose-200/80 bg-[var(--app-surface)] dark:border-rose-900/50">
        <div className="custom-scrollbar max-h-[55vh] min-h-[260px] overflow-auto">
          <table className="w-full min-w-[520px] border-collapse text-right text-xs">
            <thead className="sticky top-0 z-10 border-b border-rose-200/80 bg-rose-50/95 text-[11px] font-bold text-rose-800 backdrop-blur-xs dark:border-rose-900/60 dark:bg-slate-800 dark:text-rose-300">
              <tr>
                <th className="w-8 px-2.5 py-2 text-center">#</th>
                <th className="px-2.5 py-2">الصنف</th>
                <th className="w-20 px-2 py-2 text-center">المباع</th>
                <th className="w-24 px-2 py-2 text-left">السعر</th>
                <th className="w-36 px-2.5 py-2 text-center">كمية الإرجاع</th>
                <th className="w-28 px-2.5 py-2 text-left">قيمة الإرجاع</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-100 dark:divide-slate-800">
              {invoiceItems.map((item: InvoiceItem, index: number) => {
                const currentQty = returnItems[item.id] || 0;
                const isSelected = currentQty > 0;
                return (
                  <tr
                    key={item.id}
                    className={
                      isSelected
                        ? 'bg-rose-50/60 dark:bg-rose-950/25'
                        : 'hover:bg-slate-50/80 dark:hover:bg-slate-800/40'
                    }
                  >
                    <td className="px-2.5 py-2 text-center font-mono text-[11px] text-slate-400">
                      {index + 1}
                    </td>
                    <td className="px-2.5 py-2">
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
                      {ensureLatinDigits(item.quantity)}
                    </td>
                    <td className="px-2 py-2 text-left font-mono text-xs font-bold text-slate-700 dark:text-slate-300" dir="ltr">
                      {formatCurrency(item.unit_price, invoiceCurrency)}
                    </td>
                    <td className="px-2.5 py-2">
                      <div className="flex items-center justify-center gap-1.5">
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
                          className="w-16 rounded-lg border border-slate-300 bg-white px-2 py-1 text-center font-mono text-xs font-bold focus:border-rose-500 focus:outline-none focus:ring-2 focus:ring-rose-200 dark:border-slate-600 dark:bg-slate-700 dark:text-white"
                        />
                        <button
                          type="button"
                          onClick={() => {
                            updateReturnQuantity(item.id, isSelected ? 0 : item.quantity);
                          }}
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
