import React, { useEffect, useMemo, useState } from 'react';
import {
  AlertTriangle,
  CheckSquare,
  Eraser,
  GitMerge,
  Loader2,
  Package,
  RefreshCw,
  Search,
  ShieldCheck,
  Sparkles,
  Square,
  Trash2,
  X,
} from 'lucide-react';
import Button from '../../../../ui/base/Button';
import { cn, formatCurrency } from '../../../../core/utils';
import { EntityInfoDot } from '../../../entity-inspector';
import type { DuplicateProductItem } from '../../api/productMergeApi';
import { useManualMergeProductSearch } from '../../hooks/useProductDuplicates';
import {
  detectMergeConflicts,
  resolveDisplaySize,
  splitAlternativeNumbers,
} from './productMergeUtils';

const MANUAL_PAGE_SIZE = 50;

interface ManualProductMergeTabProps {
  selectedItems: DuplicateProductItem[];
  masterId: string;
  onToggleItem: (item: DuplicateProductItem) => void;
  onSetMasterId: (id: string) => void;
  onRemoveItem: (id: string) => void;
  onClearSelection: () => void;
  onOpenConfirmModal: () => void;
}

export const ManualProductMergeTab: React.FC<ManualProductMergeTabProps> = ({
  selectedItems,
  masterId,
  onToggleItem,
  onSetMasterId,
  onRemoveItem,
  onClearSelection,
  onOpenConfirmModal,
}) => {
  const [queryInput, setQueryInput] = useState('');
  const [partNumberInput, setPartNumberInput] = useState('');
  const [nameInput, setNameInput] = useState('');
  const [brandInput, setBrandInput] = useState('');
  const [sizeInput, setSizeInput] = useState('');
  const [altInput, setAltInput] = useState('');
  const [onlyWithStock, setOnlyWithStock] = useState(false);
  const [allowBrowseAll, setAllowBrowseAll] = useState(false);
  const [pageIdx, setPageIdx] = useState(0);

  const [debouncedFilters, setDebouncedFilters] = useState({
    query: '',
    partNumber: '',
    name: '',
    brand: '',
    size: '',
    alternativeNumber: '',
  });

  useEffect(() => {
    const timer = setTimeout(() => {
      setDebouncedFilters({
        query: queryInput.trim(),
        partNumber: partNumberInput.trim(),
        name: nameInput.trim(),
        brand: brandInput.trim(),
        size: sizeInput.trim(),
        alternativeNumber: altInput.trim(),
      });
      setPageIdx(0);
    }, 300);
    return () => clearTimeout(timer);
  }, [queryInput, partNumberInput, nameInput, brandInput, sizeInput, altInput]);

  const hasActiveFilter = Boolean(
    debouncedFilters.query ||
      debouncedFilters.partNumber ||
      debouncedFilters.name ||
      debouncedFilters.brand ||
      debouncedFilters.size ||
      debouncedFilters.alternativeNumber ||
      onlyWithStock ||
      allowBrowseAll
  );

  const { data, isLoading, isFetching, isError, refetch } = useManualMergeProductSearch({
    ...debouncedFilters,
    onlyWithStock,
    allowBrowseAll,
    limit: MANUAL_PAGE_SIZE,
    offset: pageIdx * MANUAL_PAGE_SIZE,
  });

  const items = data?.items ?? [];
  const totalCount = data?.total_count ?? 0;
  const totalPages = Math.max(1, Math.ceil(totalCount / MANUAL_PAGE_SIZE));

  const selectedIdsSet = useMemo(
    () => new Set(selectedItems.map(i => i.id)),
    [selectedItems]
  );

  const basketConflicts = useMemo(
    () => detectMergeConflicts(selectedItems),
    [selectedItems]
  );

  const combinedBasketStock = useMemo(
    () => selectedItems.reduce((sum, i) => sum + (Number(i.total_stock) || 0), 0),
    [selectedItems]
  );

  const handleResetFilters = () => {
    setQueryInput('');
    setPartNumberInput('');
    setNameInput('');
    setBrandInput('');
    setSizeInput('');
    setAltInput('');
    setOnlyWithStock(false);
    setAllowBrowseAll(false);
    setPageIdx(0);
  };

  const handleFindSimilar = (item: DuplicateProductItem) => {
    setQueryInput('');
    setBrandInput('');
    setSizeInput('');
    setAltInput('');
    if (item.part_number?.trim()) {
      setPartNumberInput(item.part_number.trim());
      setNameInput('');
    } else {
      const firstWords = (item.name_ar || '').trim().split(/\s+/).slice(0, 2).join(' ');
      setPartNumberInput('');
      setNameInput(firstWords);
    }
    if (!selectedIdsSet.has(item.id)) {
      onToggleItem(item);
    }
  };

  return (
    <div className="flex min-h-0 flex-1 flex-col gap-2 overflow-hidden">
      {/* 5-Criteria + General Search Toolbar */}
      <div className="flex-none rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-2.5 shadow-2xs">
        <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-6">
          <div>
            <label className="mb-1 block text-[10px] font-black text-[var(--app-text-secondary)]">
              رقم القطعة / SKU
            </label>
            <input
              type="text"
              dir="ltr"
              value={partNumberInput}
              onChange={e => setPartNumberInput(e.target.value)}
              placeholder="مثال: 04465-33450"
              className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 font-mono text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
            />
          </div>

          <div>
            <label className="mb-1 block text-[10px] font-black text-[var(--app-text-secondary)]">
              اسم القطعة
            </label>
            <input
              type="text"
              value={nameInput}
              onChange={e => setNameInput(e.target.value)}
              placeholder="مثال: فحمات فرامل أمامي"
              className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
            />
          </div>

          <div>
            <label className="mb-1 block text-[10px] font-black text-[var(--app-text-secondary)]">
              الشركة الصانعة
            </label>
            <input
              type="text"
              value={brandInput}
              onChange={e => setBrandInput(e.target.value)}
              placeholder="مثال: TOYOTA / DENSO"
              className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
            />
          </div>

          <div>
            <label className="mb-1 block text-[10px] font-black text-[var(--app-text-secondary)]">
              المقاس
            </label>
            <input
              type="text"
              dir="ltr"
              value={sizeInput}
              onChange={e => setSizeInput(e.target.value)}
              placeholder="STD / 0.25 / 45*65*8"
              className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 font-mono text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
            />
          </div>

          <div>
            <label className="mb-1 block text-[10px] font-black text-[var(--app-text-secondary)]">
              الأرقام البديلة
            </label>
            <input
              type="text"
              dir="ltr"
              value={altInput}
              onChange={e => setAltInput(e.target.value)}
              placeholder="رقم بديل أو مرجع"
              className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 font-mono text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
            />
          </div>

          <div>
            <label className="mb-1 block text-[10px] font-black text-[var(--app-text-secondary)]">
              بحث سريع شامل
            </label>
            <div className="relative">
              <Search
                size={13}
                className="pointer-events-none absolute right-2.5 top-1/2 -translate-y-1/2 text-[var(--app-text-secondary)]"
              />
              <input
                type="text"
                value={queryInput}
                onChange={e => setQueryInput(e.target.value)}
                placeholder="أي كلمة أو باركود..."
                className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] py-1.5 pl-2.5 pr-8 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
              />
            </div>
          </div>
        </div>

        <div className="mt-2 flex flex-wrap items-center justify-between gap-2 border-t border-[var(--app-border)] pt-2">
          <div className="flex flex-wrap items-center gap-3">
            <label className="inline-flex cursor-pointer items-center gap-1.5 text-xs font-bold text-[var(--app-text)]">
              <input
                type="checkbox"
                checked={onlyWithStock}
                onChange={e => {
                  setOnlyWithStock(e.target.checked);
                  setPageIdx(0);
                }}
                className="h-3.5 w-3.5 rounded accent-orange-600"
              />
              <span>المتوفر بالمخزون فقط</span>
            </label>

            {!hasActiveFilter && (
              <button
                type="button"
                onClick={() => setAllowBrowseAll(true)}
                className="text-xs font-black text-orange-600 hover:underline dark:text-orange-400"
              >
                عرض جميع الأصناف
              </button>
            )}

            {hasActiveFilter && (
              <span className="text-[11px] font-bold text-[var(--app-text-secondary)]">
                نتائج البحث:{' '}
                <strong className="font-mono text-[var(--app-text)]">
                  {totalCount.toLocaleString()}
                </strong>{' '}
                صنف
              </span>
            )}
          </div>

          <div className="flex items-center gap-1.5">
            <Button
              size="sm"
              variant="outline"
              onClick={handleResetFilters}
              leftIcon={<Eraser size={13} />}
            >
              مسح الحقول
            </Button>
            {hasActiveFilter && (
              <Button
                size="sm"
                variant="outline"
                onClick={() => void refetch()}
                isLoading={isFetching}
                leftIcon={<RefreshCw size={13} />}
              >
                تحديث
              </Button>
            )}
          </div>
        </div>
      </div>

      {/* Selected Merge Basket Dock */}
      {selectedItems.length > 0 && (
        <div className="flex-none rounded-xl border-2 border-orange-400/80 bg-orange-50/85 px-3 py-2 shadow-xs dark:border-orange-800 dark:bg-orange-950/30">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex flex-wrap items-center gap-2">
              <span className="inline-flex items-center gap-1 rounded-lg bg-orange-600 px-2 py-0.5 text-xs font-black text-white">
                <GitMerge size={13} />
                سلة الدمج اليدوي ({selectedItems.length})
              </span>
              <span className="text-[11px] font-bold text-[var(--app-text)]">
                المخزون المجمع:{' '}
                <strong className="font-mono text-emerald-700 dark:text-emerald-400">
                  {combinedBasketStock}
                </strong>
              </span>
              {basketConflicts.hasSizeConflict && (
                <span className="inline-flex items-center gap-1 rounded border border-rose-300 bg-rose-100 px-2 py-0.5 text-[10px] font-black text-rose-800 dark:border-rose-800 dark:bg-rose-950/60 dark:text-rose-200">
                  <AlertTriangle size={11} />
                  اختلاف مقاس: {basketConflicts.distinctSizes.join(' / ')}
                </span>
              )}
              {basketConflicts.hasBrandConflict && (
                <span className="inline-flex items-center gap-1 rounded border border-amber-300 bg-amber-100 px-2 py-0.5 text-[10px] font-black text-amber-900 dark:border-amber-800 dark:bg-amber-950/50 dark:text-amber-200">
                  <AlertTriangle size={11} />
                  اختلاف شركة: {basketConflicts.distinctBrands.join(' / ')}
                </span>
              )}
            </div>

            <div className="flex items-center gap-2">
              <Button
                size="sm"
                variant="outline"
                onClick={onClearSelection}
                leftIcon={<Trash2 size={13} />}
              >
                إفراغ السلة
              </Button>
              <Button
                size="sm"
                variant="primary"
                disabled={selectedItems.length < 2}
                onClick={onOpenConfirmModal}
                leftIcon={<GitMerge size={14} />}
                className="bg-orange-600 hover:bg-orange-700"
              >
                {selectedItems.length < 2
                  ? 'اختر صنفاً ثانياً للدمج'
                  : `مراجعة ودمج (${selectedItems.length - 1}) في الرئيسي`}
              </Button>
            </div>
          </div>

          <div className="mt-2 flex flex-wrap gap-1.5">
            {selectedItems.map(item => {
              const isMaster = item.id === masterId;
              const sz = resolveDisplaySize(item);
              return (
                <div
                  key={item.id}
                  className={cn(
                    'flex items-center gap-2 rounded-lg border px-2 py-1 text-[11px]',
                    isMaster
                      ? 'border-emerald-500 bg-emerald-50 text-emerald-950 dark:border-emerald-700 dark:bg-emerald-950/50 dark:text-emerald-100'
                      : 'border-[var(--app-border)] bg-[var(--app-surface)] text-[var(--app-text)]'
                  )}
                >
                  <label className="inline-flex cursor-pointer items-center gap-1.5 font-bold">
                    <input
                      type="radio"
                      name="manual-basket-master"
                      checked={isMaster}
                      onChange={() => onSetMasterId(item.id)}
                      className="h-3.5 w-3.5 accent-emerald-600"
                    />
                    <span className="max-w-[180px] truncate font-black">{item.name_ar}</span>
                    {item.part_number && (
                      <span dir="ltr" className="font-mono text-[10px] text-orange-700 dark:text-orange-300">
                        {item.part_number}
                      </span>
                    )}
                    {item.brand && (
                      <span className="text-[10px] text-indigo-700 dark:text-indigo-300">
                        [{item.brand}]
                      </span>
                    )}
                    {sz.value !== '—' && (
                      <span dir="ltr" className="font-mono text-[10px] text-amber-700 dark:text-amber-300">
                        ({sz.value})
                      </span>
                    )}
                    {isMaster && (
                      <span className="inline-flex items-center gap-0.5 rounded bg-emerald-600 px-1 py-0.5 text-[10px] font-black text-white">
                        <ShieldCheck size={10} />
                        رئيسي
                      </span>
                    )}
                  </label>
                  <button
                    type="button"
                    onClick={() => onRemoveItem(item.id)}
                    className="rounded p-0.5 text-[var(--app-text-secondary)] hover:bg-rose-100 hover:text-rose-700 dark:hover:bg-rose-950/60"
                    title="إزالة من السلة"
                    aria-label={`إزالة ${item.name_ar}`}
                  >
                    <X size={12} />
                  </button>
                </div>
              );
            })}
          </div>
        </div>
      )}

      {/* Results Table */}
      <div className="flex min-h-0 flex-1 flex-col overflow-hidden rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-xs">
        {!hasActiveFilter ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-3 p-8 text-center">
            <div className="flex h-12 w-12 items-center justify-center rounded-2xl bg-orange-100 text-orange-700 dark:bg-orange-950/50 dark:text-orange-400">
              <Search size={24} />
            </div>
            <div>
              <h3 className="text-sm font-black text-[var(--app-text)]">
                ابحث يدوياً لدمج أي أصناف متشابهة أو بديلة
              </h3>
              <p className="mt-1 max-w-xl text-xs font-semibold text-[var(--app-text-secondary)]">
                استخدم حقول البحث أعلاه حسب <strong>رقم القطعة</strong> أو <strong>اسمها</strong> أو{' '}
                <strong>الشركة الصانعة</strong> أو <strong>المقاس</strong> أو{' '}
                <strong>الأرقام البديلة</strong>، ثم حدد الصنف الرئيسي والمكررات واضغط على زر الدمج.
              </p>
            </div>
            <Button
              size="sm"
              variant="outline"
              onClick={() => setAllowBrowseAll(true)}
              leftIcon={<Package size={14} />}
            >
              تصفح جميع الأصناف النشطة
            </Button>
          </div>
        ) : isLoading ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-3 p-10">
            <Loader2 size={28} className="animate-spin text-orange-600" />
            <p className="text-xs font-bold text-[var(--app-text-secondary)]">
              جاري البحث في قاعدة بيانات الأصناف...
            </p>
          </div>
        ) : isError ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-3 p-8 text-center">
            <p className="text-xs font-bold text-rose-600">
              تعذر تحميل نتائج البحث. يرجى المحاولة مرة أخرى.
            </p>
            <Button size="sm" variant="primary" onClick={() => void refetch()}>
              إعادة المحاولة
            </Button>
          </div>
        ) : items.length === 0 ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-2 p-10 text-center">
            <Search size={32} className="text-[var(--app-text-secondary)] opacity-60" />
            <h3 className="text-sm font-black text-[var(--app-text)]">
              لا توجد أصناف مطابقة لمعايير البحث
            </h3>
            <p className="text-xs text-[var(--app-text-secondary)]">
              جرّب تقليل شروط البحث أو مسح أحد الحقول.
            </p>
          </div>
        ) : (
          <div className="custom-scrollbar min-h-0 flex-1 overflow-auto">
            <table className="w-full min-w-[1240px] border-collapse text-right text-xs">
              <thead className="sticky top-0 z-20 bg-[var(--app-surface)] shadow-xs">
                <tr className="border-b-2 border-[var(--app-border)] text-[11px] font-black">
                  <th className="w-12 border-l border-[var(--app-border)] px-2 py-2.5 text-center">
                    تحديد
                  </th>
                  <th className="w-10 border-l border-[var(--app-border)] px-2 py-2.5 text-center">
                    #
                  </th>
                  <th className="min-w-[240px] border-l border-[var(--app-border)] px-3 py-2.5">
                    اسم القطعة
                  </th>
                  <th className="w-36 border-l border-[var(--app-border)] px-3 py-2.5 text-center">
                    رقم القطعة
                  </th>
                  <th className="w-32 border-l border-[var(--app-border)] px-3 py-2.5 text-center">
                    الشركة الصانعة
                  </th>
                  <th className="w-24 border-l border-[var(--app-border)] px-2.5 py-2.5 text-center">
                    المقاس
                  </th>
                  <th className="min-w-[170px] border-l border-[var(--app-border)] px-2.5 py-2.5">
                    الأرقام البديلة
                  </th>
                  <th className="w-28 border-l border-[var(--app-border)] px-2.5 py-2.5 text-center">
                    SKU
                  </th>
                  <th className="w-24 border-l border-[var(--app-border)] px-2.5 py-2.5 text-center">
                    سعر البيع
                  </th>
                  <th className="w-24 border-l border-[var(--app-border)] px-2.5 py-2.5 text-center">
                    التكلفة
                  </th>
                  <th className="w-16 border-l border-[var(--app-border)] px-2 py-2.5 text-center">
                    الفواتير
                  </th>
                  <th className="min-w-[150px] border-l border-[var(--app-border)] px-2.5 py-2.5">
                    المخزون بكل فرع
                  </th>
                  <th className="w-40 px-2.5 py-2.5 text-center">إجراءات</th>
                </tr>
              </thead>
              <tbody>
                {items.map((item, idx) => {
                  const isSelected = selectedIdsSet.has(item.id);
                  const isMaster = isSelected && item.id === masterId;
                  const sz = resolveDisplaySize(item);
                  const altTokens = splitAlternativeNumbers(item.alternative_numbers);

                  return (
                    <tr
                      key={item.id}
                      onClick={() => onToggleItem(item)}
                      className={cn(
                        'cursor-pointer border-b border-[var(--app-border)] transition-colors',
                        isMaster
                          ? 'bg-emerald-50/70 dark:bg-emerald-950/25'
                          : isSelected
                            ? 'bg-orange-50/65 dark:bg-orange-950/25'
                            : idx % 2 === 1
                              ? 'bg-[var(--app-zebra)] hover:bg-orange-50/35 dark:hover:bg-slate-800/60'
                              : 'bg-[var(--app-surface)] hover:bg-orange-50/35 dark:hover:bg-slate-800/60'
                      )}
                    >
                      <td className="border-l border-[var(--app-border)] px-2 py-2 text-center">
                        <span className="inline-flex items-center justify-center text-orange-600">
                          {isSelected ? <CheckSquare size={16} /> : <Square size={16} className="text-[var(--app-text-secondary)]" />}
                        </span>
                      </td>
                      <td className="border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-[11px] font-bold text-[var(--app-text-secondary)]">
                        {pageIdx * MANUAL_PAGE_SIZE + idx + 1}
                      </td>
                      <td className="border-l border-[var(--app-border)] px-3 py-2">
                        <div className="flex items-start gap-1.5">
                          <div onClick={e => e.stopPropagation()}>
                            <EntityInfoDot
                              type="product"
                              id={item.id}
                              label={item.name_ar}
                              size="xs"
                              className="mt-0.5 shrink-0"
                            />
                          </div>
                          <div className="min-w-0">
                            <div className="text-[13px] font-black leading-snug text-slate-950 dark:text-white">
                              {item.name_ar}
                            </div>
                            {isMaster && (
                              <span className="mt-0.5 inline-flex items-center gap-1 rounded bg-emerald-100 px-1.5 py-0.5 text-[10px] font-black text-emerald-800 dark:bg-emerald-950/60 dark:text-emerald-300">
                                <ShieldCheck size={10} />
                                رئيسي في السلة
                              </span>
                            )}
                          </div>
                        </div>
                      </td>
                      <td
                        className="border-l border-[var(--app-border)] bg-orange-50/40 px-2.5 py-2 text-center font-mono text-xs font-black text-slate-950 dark:bg-orange-950/20 dark:text-orange-200"
                        dir="ltr"
                      >
                        {item.part_number || '—'}
                      </td>
                      <td className="border-l border-[var(--app-border)] bg-indigo-50/35 px-2.5 py-2 text-center text-xs font-black text-indigo-950 dark:bg-indigo-950/20 dark:text-indigo-200">
                        {item.brand || '—'}
                      </td>
                      <td
                        className={cn(
                          'border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-xs font-black',
                          sz.value !== '—'
                            ? 'bg-amber-50/65 text-amber-950 dark:bg-amber-950/25 dark:text-amber-200'
                            : 'text-[var(--app-text-secondary)]'
                        )}
                        dir="ltr"
                      >
                        {sz.value}
                      </td>
                      <td className="border-l border-[var(--app-border)] px-2.5 py-2">
                        {altTokens.length > 0 ? (
                          <div className="flex flex-wrap gap-1" dir="ltr">
                            {altTokens.slice(0, 4).map((tok, tIdx) => (
                              <span
                                key={tIdx}
                                className="rounded border border-slate-200 bg-slate-100 px-1.5 py-0.5 font-mono text-[10px] font-bold text-slate-800 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-200"
                              >
                                {tok}
                              </span>
                            ))}
                            {altTokens.length > 4 && (
                              <span className="text-[10px] font-bold text-[var(--app-text-secondary)]">
                                +{altTokens.length - 4}
                              </span>
                            )}
                          </div>
                        ) : (
                          <span className="text-[11px] text-[var(--app-text-secondary)]">—</span>
                        )}
                      </td>
                      <td
                        className="border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-[11px] font-bold text-[var(--app-text-secondary)]"
                        dir="ltr"
                      >
                        {item.sku}
                      </td>
                      <td
                        className="border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-xs font-extrabold text-slate-900 dark:text-slate-100"
                        dir="ltr"
                      >
                        {formatCurrency(item.sale_price)}
                      </td>
                      <td
                        className="border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-xs font-semibold text-[var(--app-text-secondary)]"
                        dir="ltr"
                      >
                        {formatCurrency(item.cost_price)}
                      </td>
                      <td className="border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-xs font-black text-slate-900 dark:text-slate-100">
                        {item.invoice_count}
                      </td>
                      <td className="border-l border-[var(--app-border)] px-2.5 py-2">
                        {item.stock_by_branch && item.stock_by_branch.length > 0 ? (
                          <div className="flex flex-wrap gap-1">
                            {item.stock_by_branch.map((sb, sbIdx) => (
                              <span
                                key={sbIdx}
                                className="rounded border border-emerald-200 bg-emerald-50 px-1.5 py-0.5 text-[10px] font-extrabold text-emerald-800 dark:border-emerald-800/60 dark:bg-emerald-950/40 dark:text-emerald-300"
                              >
                                {sb.branch_name}: <span className="font-mono font-black">{sb.quantity}</span>
                              </span>
                            ))}
                          </div>
                        ) : (
                          <span className="font-mono text-[11px] font-bold text-[var(--app-text-secondary)]">
                            {item.total_stock || 0}
                          </span>
                        )}
                      </td>
                      <td
                        className="px-2 py-2 text-center"
                        onClick={e => e.stopPropagation()}
                      >
                        <div className="flex items-center justify-center gap-1">
                          <button
                            type="button"
                            onClick={() => {
                              if (!isSelected) onToggleItem(item);
                              onSetMasterId(item.id);
                            }}
                            className={cn(
                              'rounded-md border px-2 py-1 text-[10px] font-black transition-colors',
                              isMaster
                                ? 'border-emerald-500 bg-emerald-600 text-white'
                                : 'border-emerald-300 bg-emerald-50 text-emerald-800 hover:bg-emerald-600 hover:text-white dark:border-emerald-800 dark:bg-emerald-950/40 dark:text-emerald-300'
                            )}
                            title="تعيين كصنف رئيسي في السلة"
                          >
                            {isMaster ? 'رئيسي' : 'اعتماد رئيسي'}
                          </button>
                          <button
                            type="button"
                            onClick={() => handleFindSimilar(item)}
                            className="inline-flex items-center gap-0.5 rounded-md border border-orange-300 bg-orange-50 px-2 py-1 text-[10px] font-black text-orange-800 hover:bg-orange-600 hover:text-white dark:border-orange-800 dark:bg-orange-950/40 dark:text-orange-300"
                            title="بحث سريع عن الأصناف المشابهة لهذا الصنف"
                          >
                            <Sparkles size={10} />
                            مشابهات
                          </button>
                        </div>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}

        {/* Pagination Bar */}
        {hasActiveFilter && totalCount > MANUAL_PAGE_SIZE && (
          <div className="flex flex-none items-center justify-between border-t border-[var(--app-border)] bg-[var(--app-surface)] px-4 py-2 text-xs">
            <span className="font-bold text-[var(--app-text-secondary)]">
              صفحة <strong className="font-mono text-[var(--app-text)]">{pageIdx + 1}</strong> من{' '}
              <strong className="font-mono text-[var(--app-text)]">{totalPages}</strong> (إجمالي{' '}
              <strong className="font-mono text-orange-600 dark:text-orange-400">
                {totalCount.toLocaleString()}
              </strong>{' '}
              صنف)
            </span>
            <div className="flex gap-2">
              <Button
                size="sm"
                variant="outline"
                disabled={pageIdx === 0 || isFetching}
                onClick={() => setPageIdx(p => Math.max(0, p - 1))}
              >
                السابق
              </Button>
              <Button
                size="sm"
                variant="outline"
                disabled={pageIdx + 1 >= totalPages || isFetching}
                onClick={() => setPageIdx(p => p + 1)}
              >
                التالي
              </Button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
};
