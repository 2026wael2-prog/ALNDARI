import React, { useEffect, useMemo, useState } from 'react';
import {
  AlertTriangle,
  GitMerge,
  Loader2,
  Package,
  RotateCcw,
  Ruler,
  ShieldCheck,
  Sparkles,
  X,
} from 'lucide-react';
import Button from '../../../../ui/base/Button';
import { cn, formatCurrency } from '../../../../core/utils';
import type { DuplicateProductItem, MergeProductOverrides } from '../../api/productMergeApi';
import {
  aggregateBranchStock,
  buildMergedAlternativeNumbers,
  detectMergeConflicts,
  resolveDisplaySize,
} from './productMergeUtils';

interface ManualMergeConfirmModalProps {
  isOpen: boolean;
  items: DuplicateProductItem[];
  initialMasterId: string;
  isSubmitting: boolean;
  onClose: () => void;
  onConfirm: (payload: {
    masterId: string;
    duplicateIds: string[];
    overrides: MergeProductOverrides;
  }) => Promise<void> | void;
}

export const ManualMergeConfirmModal: React.FC<ManualMergeConfirmModalProps> = ({
  isOpen,
  items,
  initialMasterId,
  isSubmitting,
  onClose,
  onConfirm,
}) => {
  const [masterId, setMasterId] = useState(initialMasterId);
  const [nameAr, setNameAr] = useState('');
  const [partNumber, setPartNumber] = useState('');
  const [brand, setBrand] = useState('');
  const [size, setSize] = useState('');
  const [alternativeNumbers, setAlternativeNumbers] = useState('');

  const master = useMemo(
    () => items.find(i => i.id === masterId) ?? items[0] ?? null,
    [items, masterId]
  );

  const duplicates = useMemo(
    () => (master ? items.filter(i => i.id !== master.id) : []),
    [items, master]
  );

  useEffect(() => {
    if (!isOpen) return;
    const targetId =
      initialMasterId && items.some(i => i.id === initialMasterId)
        ? initialMasterId
        : (items[0]?.id ?? '');
    setMasterId(targetId);
  }, [isOpen, initialMasterId, items]);

  useEffect(() => {
    if (!isOpen || !master) return;
    setNameAr(master.name_ar || '');
    setPartNumber(master.part_number || '');
    setBrand(master.brand || '');
    const resolved = resolveDisplaySize(master);
    setSize(resolved.value === '—' ? '' : resolved.value);
    setAlternativeNumbers(buildMergedAlternativeNumbers(master, duplicates));
  }, [isOpen, master?.id]);

  const conflicts = useMemo(() => detectMergeConflicts(items), [items]);
  const combinedBranchStock = useMemo(() => aggregateBranchStock(items), [items]);
  const totalInvoices = useMemo(
    () => items.reduce((sum, it) => sum + (Number(it.invoice_count) || 0), 0),
    [items]
  );
  const totalStock = useMemo(
    () => items.reduce((sum, it) => sum + (Number(it.total_stock) || 0), 0),
    [items]
  );

  const uniqueNames = useMemo(
    () => Array.from(new Set(items.map(i => (i.name_ar ?? '').trim()).filter(Boolean))),
    [items]
  );
  const uniquePartNumbers = useMemo(
    () => Array.from(new Set(items.map(i => (i.part_number ?? '').trim()).filter(Boolean))),
    [items]
  );
  const uniqueBrands = useMemo(
    () => Array.from(new Set(items.map(i => (i.brand ?? '').trim()).filter(Boolean))),
    [items]
  );
  const uniqueSizes = useMemo(
    () =>
      Array.from(
        new Set(
          items
            .map(i => resolveDisplaySize(i).value)
            .filter(v => v !== '—')
        )
      ),
    [items]
  );

  if (!isOpen || !master || duplicates.length === 0) return null;

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!nameAr.trim()) return;
    await onConfirm({
      masterId: master.id,
      duplicateIds: duplicates.map(d => d.id),
      overrides: {
        name_ar: nameAr.trim(),
        part_number: partNumber.trim(),
        brand: brand.trim(),
        size: size.trim(),
        alternative_numbers: alternativeNumbers.trim(),
      },
    });
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/65 p-2 backdrop-blur-xs sm:p-4"
      dir="rtl"
      onClick={onClose}
    >
      <div
        className="flex max-h-[92dvh] w-full max-w-4xl flex-col overflow-hidden rounded-2xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-2xl"
        onClick={e => e.stopPropagation()}
      >
        {/* Modal Header */}
        <div className="flex flex-none items-center justify-between border-b border-[var(--app-border)] bg-orange-50/60 px-4 py-3 dark:bg-orange-950/25">
          <div className="flex items-center gap-2.5">
            <div className="flex h-9 w-9 items-center justify-center rounded-xl bg-orange-600 text-white shadow-xs">
              <GitMerge size={18} />
            </div>
            <div>
              <h3 className="text-sm font-black text-[var(--app-text)]">
                مراجعة وتأكيد دمج {items.length} أصناف
              </h3>
              <p className="text-[11px] font-semibold text-[var(--app-text-secondary)]">
                سيبقى صنف رئيسي واحد وتُؤرشف {duplicates.length} أصناف مع نقل كامل المخزون والفواتير والأرقام البديلة
              </p>
            </div>
          </div>
          <button
            type="button"
            onClick={onClose}
            disabled={isSubmitting}
            className="rounded-lg p-1.5 text-[var(--app-text-secondary)] transition-colors hover:bg-black/5 dark:hover:bg-white/10"
            aria-label="إغلاق"
          >
            <X size={18} />
          </button>
        </div>

        <form onSubmit={e => void handleSubmit(e)} className="flex min-h-0 flex-1 flex-col">
          <div className="custom-scrollbar min-h-0 flex-1 space-y-4 overflow-y-auto p-4">
            {/* Conflict Warnings */}
            {(conflicts.hasSizeConflict ||
              conflicts.hasBrandConflict ||
              conflicts.hasPartNumberConflict) && (
              <div className="rounded-xl border border-amber-300 bg-amber-50/90 p-3 text-xs text-amber-950 dark:border-amber-800/70 dark:bg-amber-950/30 dark:text-amber-200">
                <div className="mb-1.5 flex items-center gap-1.5 font-black">
                  <AlertTriangle size={15} className="shrink-0 text-amber-600" />
                  <span>تنبيه اختلاف بيانات بين الأصناف المختارة — يرجى التأكد قبل التأكيد النهائي:</span>
                </div>
                <ul className="space-y-1 pr-5 text-[11px] font-bold">
                  {conflicts.hasSizeConflict && (
                    <li className="list-disc">
                      المقاسات مختلفة:{' '}
                      <span dir="ltr" className="font-mono font-black">
                        {conflicts.distinctSizes.join('  vs  ')}
                      </span>
                    </li>
                  )}
                  {conflicts.hasBrandConflict && (
                    <li className="list-disc">
                      الشركات الصانعة مختلفة: <span>{conflicts.distinctBrands.join('  /  ')}</span>
                    </li>
                  )}
                  {conflicts.hasPartNumberConflict && (
                    <li className="list-disc">
                      أرقام القطع مختلفة:{' '}
                      <span dir="ltr" className="font-mono font-black">
                        {conflicts.distinctPartNumbers.join('  /  ')}
                      </span>{' '}
                      (ستُحفظ أرقام المكررات تلقائياً في الأرقام البديلة)
                    </li>
                  )}
                </ul>
              </div>
            )}

            {/* Master Selector List */}
            <div>
              <div className="mb-2 flex items-center justify-between">
                <span className="text-xs font-black text-[var(--app-text)]">
                  1. اختر الصنف الرئيسي الذي سيبقى فعّالاً:
                </span>
                <span className="text-[11px] font-bold text-[var(--app-text-secondary)]">
                  إجمالي المخزون المجمع:{' '}
                  <strong className="font-mono text-emerald-600 dark:text-emerald-400">
                    {totalStock}
                  </strong>{' '}
                  • الفواتير:{' '}
                  <strong className="font-mono text-blue-600 dark:text-blue-400">
                    {totalInvoices}
                  </strong>
                </span>
              </div>

              <div className="grid grid-cols-1 gap-2">
                {items.map(item => {
                  const isMaster = item.id === master.id;
                  const sz = resolveDisplaySize(item);
                  return (
                    <label
                      key={item.id}
                      className={cn(
                        'flex cursor-pointer flex-wrap items-center justify-between gap-2 rounded-xl border p-2.5 transition-all',
                        isMaster
                          ? 'border-emerald-500 bg-emerald-50/75 shadow-xs dark:border-emerald-700 dark:bg-emerald-950/30'
                          : 'border-[var(--app-border)] bg-[var(--app-bg)] hover:border-orange-400'
                      )}
                    >
                      <div className="flex min-w-0 flex-1 items-start gap-2.5">
                        <input
                          type="radio"
                          name="confirm-master-item"
                          checked={isMaster}
                          onChange={() => setMasterId(item.id)}
                          className="mt-1 h-4 w-4 shrink-0 cursor-pointer accent-emerald-600"
                        />
                        <div className="min-w-0 flex-1">
                          <div className="flex flex-wrap items-center gap-1.5">
                            <span className="text-xs font-black text-[var(--app-text)]">
                              {item.name_ar}
                            </span>
                            <span
                              className={cn(
                                'rounded px-1.5 py-0.5 text-[10px] font-black',
                                isMaster
                                  ? 'bg-emerald-600 text-white'
                                  : 'bg-rose-100 text-rose-800 dark:bg-rose-950/50 dark:text-rose-300'
                              )}
                            >
                              {isMaster ? 'رئيسي (سيبقى)' : 'سيُدمج ويُؤرشف'}
                            </span>
                          </div>
                          <div className="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-[11px] font-bold text-[var(--app-text-secondary)]">
                            <span className="inline-flex items-center gap-1">
                              <Package size={11} className="text-orange-600" />
                              رقم:{' '}
                              <strong dir="ltr" className="font-mono text-[var(--app-text)]">
                                {item.part_number || '—'}
                              </strong>
                            </span>
                            <span>
                              الشركة:{' '}
                              <strong className="text-indigo-700 dark:text-indigo-300">
                                {item.brand || '—'}
                              </strong>
                            </span>
                            <span className="inline-flex items-center gap-1">
                              <Ruler size={11} className="text-amber-600" />
                              المقاس:{' '}
                              <strong dir="ltr" className="font-mono text-[var(--app-text)]">
                                {sz.value}
                              </strong>
                            </span>
                            <span dir="ltr" className="font-mono">
                              SKU: {item.sku}
                            </span>
                          </div>
                        </div>
                      </div>

                      <div className="flex shrink-0 items-center gap-3 text-left font-mono text-[11px]">
                        <div>
                          <div className="text-[10px] text-[var(--app-text-secondary)]">المخزون</div>
                          <div className="font-black text-emerald-700 dark:text-emerald-400">
                            {item.total_stock}
                          </div>
                        </div>
                        <div>
                          <div className="text-[10px] text-[var(--app-text-secondary)]">الفواتير</div>
                          <div className="font-black text-[var(--app-text)]">
                            {item.invoice_count}
                          </div>
                        </div>
                        <div>
                          <div className="text-[10px] text-[var(--app-text-secondary)]">البيع</div>
                          <div className="font-black text-[var(--app-text)]">
                            {formatCurrency(item.sale_price)}
                          </div>
                        </div>
                      </div>
                    </label>
                  );
                })}
              </div>
            </div>

            {/* Post-Merge Combined Stock Preview */}
            {combinedBranchStock.length > 0 && (
              <div className="rounded-xl border border-emerald-200 bg-emerald-50/50 p-3 dark:border-emerald-900/50 dark:bg-emerald-950/20">
                <div className="mb-1.5 flex items-center gap-1.5 text-xs font-black text-emerald-900 dark:text-emerald-200">
                  <ShieldCheck size={14} />
                  <span>الرصيد المجمّع بعد الدمج حسب الفرع والمستودع:</span>
                </div>
                <div className="flex flex-wrap gap-1.5">
                  {combinedBranchStock.map((sb, idx) => (
                    <span
                      key={idx}
                      className="rounded-lg border border-emerald-300 bg-white px-2.5 py-1 text-[11px] font-bold text-emerald-900 dark:border-emerald-800 dark:bg-slate-900 dark:text-emerald-200"
                    >
                      {sb.branch_name} ({sb.warehouse_name}):{' '}
                      <strong className="font-mono font-black">{sb.quantity}</strong>
                    </span>
                  ))}
                </div>
              </div>
            )}

            {/* Editable Resulting Master Fields */}
            <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-bg)] p-3.5">
              <div className="mb-3 flex items-center justify-between gap-2">
                <div className="flex items-center gap-1.5 text-xs font-black text-[var(--app-text)]">
                  <Sparkles size={14} className="text-orange-600" />
                  <span>2. مراجعة وتعديل بيانات الصنف النهائي بعد الدمج:</span>
                </div>
              </div>

              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                {/* اسم القطعة */}
                <div className="sm:col-span-2">
                  <label className="mb-1 block text-[11px] font-black text-[var(--app-text)]">
                    اسم القطعة النهائي *
                  </label>
                  <input
                    type="text"
                    required
                    value={nameAr}
                    onChange={e => setNameAr(e.target.value)}
                    className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-1.5 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
                  />
                  {uniqueNames.length > 1 && (
                    <div className="mt-1 flex flex-wrap gap-1">
                      {uniqueNames.map(val => (
                        <button
                          key={val}
                          type="button"
                          onClick={() => setNameAr(val)}
                          className={cn(
                            'rounded border px-1.5 py-0.5 text-[10px] font-bold transition-colors',
                            nameAr.trim() === val
                              ? 'border-orange-500 bg-orange-100 text-orange-900 dark:bg-orange-950/60 dark:text-orange-200'
                              : 'border-[var(--app-border)] bg-[var(--app-surface)] text-[var(--app-text-secondary)] hover:border-orange-400'
                          )}
                        >
                          {val}
                        </button>
                      ))}
                    </div>
                  )}
                </div>

                {/* رقم القطعة */}
                <div>
                  <label className="mb-1 block text-[11px] font-black text-[var(--app-text)]">
                    رقم القطعة الرئيسي
                  </label>
                  <input
                    type="text"
                    dir="ltr"
                    value={partNumber}
                    onChange={e => setPartNumber(e.target.value)}
                    placeholder="مثال: 04465-33450"
                    className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-1.5 font-mono text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
                  />
                  {uniquePartNumbers.length > 1 && (
                    <div className="mt-1 flex flex-wrap gap-1">
                      {uniquePartNumbers.map(val => (
                        <button
                          key={val}
                          type="button"
                          dir="ltr"
                          onClick={() => setPartNumber(val)}
                          className={cn(
                            'rounded border px-1.5 py-0.5 font-mono text-[10px] font-bold transition-colors',
                            partNumber.trim() === val
                              ? 'border-orange-500 bg-orange-100 text-orange-900 dark:bg-orange-950/60 dark:text-orange-200'
                              : 'border-[var(--app-border)] bg-[var(--app-surface)] text-[var(--app-text-secondary)] hover:border-orange-400'
                          )}
                        >
                          {val}
                        </button>
                      ))}
                    </div>
                  )}
                </div>

                {/* الشركة الصانعة */}
                <div>
                  <label className="mb-1 block text-[11px] font-black text-[var(--app-text)]">
                    الشركة الصانعة
                  </label>
                  <input
                    type="text"
                    value={brand}
                    onChange={e => setBrand(e.target.value)}
                    placeholder="مثال: TOYOTA / DENSO"
                    className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-1.5 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
                  />
                  {uniqueBrands.length > 1 && (
                    <div className="mt-1 flex flex-wrap gap-1">
                      {uniqueBrands.map(val => (
                        <button
                          key={val}
                          type="button"
                          onClick={() => setBrand(val)}
                          className={cn(
                            'rounded border px-1.5 py-0.5 text-[10px] font-bold transition-colors',
                            brand.trim() === val
                              ? 'border-indigo-500 bg-indigo-100 text-indigo-900 dark:bg-indigo-950/60 dark:text-indigo-200'
                              : 'border-[var(--app-border)] bg-[var(--app-surface)] text-[var(--app-text-secondary)] hover:border-indigo-400'
                          )}
                        >
                          {val}
                        </button>
                      ))}
                    </div>
                  )}
                </div>

                {/* المقاس */}
                <div>
                  <label className="mb-1 block text-[11px] font-black text-[var(--app-text)]">
                    المقاس
                  </label>
                  <input
                    type="text"
                    dir="ltr"
                    value={size}
                    onChange={e => setSize(e.target.value)}
                    placeholder="STD / 0.25 / 45*65*8"
                    className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-1.5 font-mono text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
                  />
                  {uniqueSizes.length > 0 && (
                    <div className="mt-1 flex flex-wrap gap-1">
                      {uniqueSizes.map(val => (
                        <button
                          key={val}
                          type="button"
                          dir="ltr"
                          onClick={() => setSize(val)}
                          className={cn(
                            'rounded border px-1.5 py-0.5 font-mono text-[10px] font-bold transition-colors',
                            size.trim() === val
                              ? 'border-amber-500 bg-amber-100 text-amber-900 dark:bg-amber-950/60 dark:text-amber-200'
                              : 'border-[var(--app-border)] bg-[var(--app-surface)] text-[var(--app-text-secondary)] hover:border-amber-400'
                          )}
                        >
                          {val}
                        </button>
                      ))}
                    </div>
                  )}
                </div>

                {/* الأرقام البديلة */}
                <div className="sm:col-span-2">
                  <div className="mb-1 flex items-center justify-between gap-2">
                    <label className="text-[11px] font-black text-[var(--app-text)]">
                      الأرقام البديلة المجمّعة (مفصولة بفاصلة)
                    </label>
                    <button
                      type="button"
                      onClick={() =>
                        setAlternativeNumbers(buildMergedAlternativeNumbers(master, duplicates))
                      }
                      className="inline-flex items-center gap-1 text-[10px] font-black text-orange-600 hover:underline dark:text-orange-400"
                    >
                      <RotateCcw size={11} />
                      إعادة التوليد من المكررات
                    </button>
                  </div>
                  <textarea
                    rows={2}
                    dir="ltr"
                    value={alternativeNumbers}
                    onChange={e => setAlternativeNumbers(e.target.value)}
                    placeholder="مثال: 04465-33451, ALT-200, SKU-OLD"
                    className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-1.5 font-mono text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
                  />
                </div>
              </div>
            </div>
          </div>

          {/* Modal Footer */}
          <div className="flex flex-none items-center justify-between gap-2 border-t border-[var(--app-border)] bg-[var(--app-surface)] px-4 py-3">
            <span className="text-[11px] font-bold text-[var(--app-text-secondary)]">
              سيتم أرشفة{' '}
              <strong className="font-mono text-rose-600">{duplicates.length}</strong> صنف ونقل كامل الأرصدة إلى{' '}
              <strong className="font-mono text-emerald-700 dark:text-emerald-400">
                {master.sku}
              </strong>
            </span>
            <div className="flex items-center gap-2">
              <Button type="button" variant="outline" size="sm" onClick={onClose} disabled={isSubmitting}>
                إلغاء
              </Button>
              <Button
                type="submit"
                variant="primary"
                size="sm"
                isLoading={isSubmitting}
                disabled={isSubmitting || !nameAr.trim()}
                leftIcon={isSubmitting ? <Loader2 size={14} className="animate-spin" /> : <GitMerge size={14} />}
                className="bg-orange-600 hover:bg-orange-700"
              >
                تأكيد الدمج النهائي ({duplicates.length})
              </Button>
            </div>
          </div>
        </form>
      </div>
    </div>
  );
};
