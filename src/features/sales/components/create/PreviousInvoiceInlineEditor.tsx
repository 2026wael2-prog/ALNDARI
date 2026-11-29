/* eslint-disable max-lines-per-function, complexity */
import React, { useEffect } from 'react';
import { ArrowRightLeft, CheckCircle2, Save, X } from 'lucide-react';
import { cn, formatCurrency } from '@/core/utils';
import PageLoader from '@/ui/base/PageLoader';
import { useEditInvoiceForm } from '../edit/useEditInvoiceForm';
import { EditInvoiceMetaBar } from '../edit/EditInvoiceMetaBar';
import { EditInvoiceItemsSection } from '../edit/EditInvoiceItemsSection';
import { EditInvoiceConfirmDialog } from '../edit/EditInvoiceConfirmDialog';

export interface PreviousInvoiceInlineEditorProps {
  invoiceId: string;
  onCancel: () => void;
  onSaved: (updatedInfo: { partyName: string; totalAmount: number }) => void;
  saveTriggerRef?: React.MutableRefObject<(() => void) | null>;
}

export const PreviousInvoiceInlineEditor: React.FC<PreviousInvoiceInlineEditorProps> = ({
  invoiceId,
  onCancel,
  onSaved,
  saveTriggerRef,
}) => {
  const form = useEditInvoiceForm({
    invoiceId,
    isOpen: true,
    onClose: onCancel,
    onSuccess: () => {
      onSaved({
        partyName: form.customerName,
        totalAmount: form.summary.total,
      });
    },
  });

  useEffect(() => {
    if (!saveTriggerRef) return;
    saveTriggerRef.current = form.handleSave;
    return () => {
      saveTriggerRef.current = null;
    };
  }, [form.handleSave, saveTriggerRef]);

  return (
    <div className="space-y-3">
      {/* شريط تنبيه وضع التعديل المباشر */}
      <div
        data-testid="previous-invoice-edit-banner"
        className="flex flex-wrap items-center justify-between gap-3 rounded-2xl border-2 border-amber-400/90 bg-gradient-to-r from-amber-50 via-orange-50/50 to-white p-3 shadow-sm dark:border-amber-600/70 dark:from-amber-950/40 dark:via-orange-950/20 dark:to-slate-900"
      >
        <div className="flex items-center gap-2.5">
          <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-amber-600 text-white shadow">
            <ArrowRightLeft size={20} />
          </div>
          <div>
            <div className="flex flex-wrap items-center gap-2">
              <span className="text-xs font-black text-amber-950 dark:text-amber-200">
                وضع تعديل الفاتورة:
              </span>
              {form.invoice?.invoice_number && (
                <span className="rounded bg-amber-600/15 px-2 py-0.5 font-mono text-xs font-black text-amber-800 dark:bg-amber-400/20 dark:text-amber-300">
                  #{form.invoice.invoice_number}
                </span>
              )}
              {form.invoice?.status && (
                <span
                  className={cn(
                    'rounded-full px-2 py-0.5 text-[10px] font-bold',
                    form.invoice.status === 'paid'
                      ? 'bg-emerald-100 text-emerald-800 dark:bg-emerald-900/50 dark:text-emerald-300'
                      : 'bg-amber-100 text-amber-800 dark:bg-amber-900/50 dark:text-amber-300'
                  )}
                >
                  {form.invoice.status === 'paid' ? 'مدفوعة' : `مرحلة (${form.invoice.status})`}
                </span>
              )}
            </div>
            <p className="mt-0.5 text-xs font-medium text-slate-600 dark:text-slate-300">
              تعديل الأصناف، الأسعار، العميل، العملة وطريقة الدفع مع تسوية القيود والمخزون تلقائياً
            </p>
          </div>
        </div>

        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={onCancel}
            disabled={form.isUpdating}
            className="flex h-9 items-center gap-1.5 rounded-lg border border-slate-300 bg-white px-3 text-xs font-bold text-slate-700 shadow-sm transition hover:bg-slate-50 active:scale-95 disabled:opacity-40 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-200 dark:hover:bg-slate-700"
          >
            <X size={14} />
            <span>إلغاء التعديل</span>
          </button>

          <button
            type="button"
            onClick={form.handleSave}
            disabled={form.isUpdating || form.invoiceLoading || form.validItemsCount === 0}
            className="flex h-9 items-center gap-1.5 rounded-lg bg-blue-600 px-3.5 text-xs font-black text-white shadow-md shadow-blue-500/20 transition hover:bg-blue-700 active:scale-95 disabled:opacity-50"
          >
            <Save size={14} />
            <span>حفظ التعديلات</span>
          </button>
        </div>
      </div>

      {/* مساحة التحرير المدمجة */}
      {form.invoiceLoading ? (
        <div className="flex h-72 items-center justify-center rounded-2xl border border-slate-200 bg-white p-6 shadow-sm dark:border-slate-800 dark:bg-slate-900">
          <PageLoader />
        </div>
      ) : form.invoiceError ? (
        <div className="rounded-2xl border border-rose-200 bg-rose-50 p-6 text-center text-xs font-bold text-rose-700 dark:border-rose-900/50 dark:bg-rose-950/30 dark:text-rose-300">
          تعذر تحميل بيانات الفاتورة للتعديل.
        </div>
      ) : (
        <div className="space-y-4 rounded-2xl border-2 border-amber-400/80 bg-[var(--app-surface)] p-3 shadow-lg sm:p-4">
          <EditInvoiceMetaBar
            partyId={form.partyId}
            customerName={form.customerName}
            onSelectParty={(id, name) => {
              form.setPartyId(id);
              form.setCustomerName(name);
            }}
            paymentMethod={form.paymentMethod}
            onPaymentMethodChange={form.setPaymentMethod}
            paymentAccountId={form.paymentAccountId}
            onPaymentAccountChange={form.setPaymentAccountId}
            paymentAccounts={form.paymentAccounts}
            issueDate={form.issueDate}
            onIssueDateChange={form.setIssueDate}
            currencyCode={form.currencyCode}
            originalCurrency={form.originalCurrency}
            isCurrencyChanged={form.isCurrencyChanged}
            exchangeRateDisplay={form.exchangeRateDisplay}
            onExchangeRateChange={form.setExchangeRateDisplay}
            onCurrencyChange={form.handleCurrencyChange}
          />

          <EditInvoiceItemsSection
            companyId={form.companyId}
            currencyCode={form.currencyCode}
            exchangeRateDisplay={form.effectiveYerRate}
            items={form.items}
            showDiscount={form.showDiscount}
            onToggleDiscount={() => form.setShowDiscount(prev => !prev)}
            onAddProduct={form.handleAddProduct}
            onAddEmptyRow={form.handleAddEmptyRow}
            onReplaceItemProduct={form.handleReplaceItemProduct}
            onQuantityChange={form.handleQuantityChange}
            onUnitPriceChange={form.handleUnitPriceChange}
            onDiscountChange={form.handleDiscountChange}
            onLineTotalChange={form.handleLineTotalChange}
            onRemoveItem={form.handleRemoveItem}
          />

          <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
            <div>
              <label className="mb-1 block text-xs font-bold text-[var(--app-text-secondary)]">
                ملاحظات الفاتورة
              </label>
              <textarea
                rows={3}
                value={form.notes}
                onChange={e => form.setNotes(e.target.value)}
                placeholder="أدخل أي ملاحظات تخص الفاتورة أو سبب التعديل..."
                className="w-full rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-2.5 text-xs text-[var(--app-text)] focus:border-blue-500 focus:outline-none"
              />
            </div>

            <div className="space-y-2 rounded-xl border border-[var(--app-border)] bg-[var(--app-bg)] p-4">
              <div className="flex justify-between text-xs font-medium text-[var(--app-text-secondary)]">
                <span>المجموع الفرعي:</span>
                <span className="font-mono font-bold text-[var(--app-text)]" dir="ltr">
                  {formatCurrency(form.summary.subtotal, form.currencyCode)}
                </span>
              </div>
              {form.summary.discount > 0 && (
                <div className="flex justify-between text-xs font-medium text-rose-600 dark:text-rose-400">
                  <span>إجمالي الخصم:</span>
                  <span className="font-mono font-bold" dir="ltr">
                    -{formatCurrency(form.summary.discount, form.currencyCode)}
                  </span>
                </div>
              )}
              {form.summary.tax > 0 && (
                <div className="flex justify-between text-xs font-medium text-[var(--app-text-secondary)]">
                  <span>الضريبة:</span>
                  <span className="font-mono font-bold text-[var(--app-text)]" dir="ltr">
                    {formatCurrency(form.summary.tax, form.currencyCode)}
                  </span>
                </div>
              )}
              <div className="flex justify-between border-t border-[var(--app-border)] pt-2 text-sm font-black text-[var(--app-text)]">
                <span>الإجمالي الجديد:</span>
                <span
                  className="font-mono text-base font-black text-emerald-600 dark:text-emerald-400"
                  dir="ltr"
                >
                  {formatCurrency(form.summary.total, form.currencyCode)}
                </span>
              </div>

              <div className="mt-3 space-y-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] p-2.5 text-xs">
                <div className="flex justify-between font-medium text-[var(--app-text-secondary)]">
                  <span>الإجمالي السابق ({form.originalCurrency}):</span>
                  <span className="font-mono font-bold text-[var(--app-text)]" dir="ltr">
                    {formatCurrency(form.oldDocumentTotal, form.originalCurrency)}
                  </span>
                </div>
                {!form.isCurrencyChanged && (
                  <div className="flex justify-between font-bold text-[var(--app-text)]">
                    <span>الفارق المحاسبي:</span>
                    <span
                      className={cn(
                        'font-mono font-black',
                        form.difference > 0
                          ? 'text-amber-600 dark:text-amber-400'
                          : form.difference < 0
                            ? 'text-emerald-600 dark:text-emerald-400'
                            : 'text-[var(--app-text-secondary)]'
                      )}
                      dir="ltr"
                    >
                      {form.difference > 0
                        ? `+${formatCurrency(form.difference, form.currencyCode)}`
                        : formatCurrency(form.difference, form.currencyCode)}
                    </span>
                  </div>
                )}
              </div>
            </div>
          </div>

          <div className="space-y-1 rounded-xl border border-blue-500/30 bg-blue-500/10 p-3 text-xs text-blue-900 dark:text-blue-200">
            <div className="flex items-center gap-2 font-bold">
              <CheckCircle2 size={16} className="shrink-0 text-blue-600 dark:text-blue-400" />
              <span>المعالجة المحاسبية والمخزنية الآلية:</span>
            </div>
            <ul className="list-disc space-y-0.5 pr-6 text-[11px] font-medium">
              <li>تسوية المخزون فورياً: إرجاع كميات الأصناف المحذوفة/المخفضة وخصم الأصناف الجديدة.</li>
              <li>تحديث قيود اليومية للعميل، الخزينة، إيراد المبيعات، والضريبة لتطابق الإجمالي الجديد.</li>
              <li>تحديث رصيد العميل وكشف الحساب تلقائياً دون أي تأثير جانبي أو تعارض.</li>
            </ul>
          </div>

          <div className="flex items-center justify-between border-t border-[var(--app-border)] pt-3">
            <button
              type="button"
              onClick={onCancel}
              disabled={form.isUpdating}
              className="rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-4 py-2 text-xs font-bold text-[var(--app-text)] transition-colors hover:bg-[var(--app-surface-hover)]"
            >
              إلغاء التعديل
            </button>

            <button
              type="button"
              onClick={form.handleSave}
              disabled={form.isUpdating || form.invoiceLoading || form.validItemsCount === 0}
              className="flex items-center gap-2 rounded-xl bg-blue-600 px-5 py-2.5 text-xs font-black text-white shadow-lg shadow-blue-500/20 transition-all hover:bg-blue-700 active:scale-95 disabled:opacity-50"
            >
              <Save size={15} />
              <span>حفظ التعديلات واعتماد القيود</span>
            </button>
          </div>
        </div>
      )}

      {form.showConfirm && (
        <EditInvoiceConfirmDialog
          customerName={form.customerName}
          paymentMethod={form.paymentMethod}
          itemsCount={form.validItemsCount}
          total={form.summary.total}
          currencyCode={form.currencyCode}
          isUpdating={form.isUpdating}
          onCancel={() => form.setShowConfirm(false)}
          onConfirm={form.executeSave}
        />
      )}
    </div>
  );
};
/* eslint-enable max-lines-per-function, complexity */

export default PreviousInvoiceInlineEditor;
