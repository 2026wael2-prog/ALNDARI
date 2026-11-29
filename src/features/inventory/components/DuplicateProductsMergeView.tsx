import React, { useEffect, useState } from 'react';
import {
  AlertTriangle,
  ArrowRightLeft,
  CheckCircle2,
  GitMerge,
  Loader2,
  Package,
  RefreshCw,
  Ruler,
  Search,
  ShieldCheck,
  SlidersHorizontal,
} from 'lucide-react';
import Button from '../../../ui/base/Button';
import { cn, formatCurrency } from '../../../core/utils';
import {
  useDuplicateProductGroups,
  useMergeDuplicateProduct,
  useMergeProductsBatch,
} from '../hooks/useProductDuplicates';
import type {
  DuplicateProductGroup,
  DuplicateProductItem,
  MergeProductOverrides,
} from '../api/productMergeApi';
import { EntityInfoDot } from '../../entity-inspector';
import { resolveDisplaySize, splitAlternativeNumbers } from './merge/productMergeUtils';
import { QuickProductMergeTab } from './merge/QuickProductMergeTab';
import { ManualProductMergeTab } from './merge/ManualProductMergeTab';
import { ManualMergeConfirmModal } from './merge/ManualMergeConfirmModal';

const PAGE_SIZE = 25;
type MergeCenterTab = 'quick' | 'manual' | 'auto';

interface ConfirmModalState {
  source: 'manual' | 'auto';
  items: DuplicateProductItem[];
  initialMasterId: string;
}

const DuplicateProductsMergeView: React.FC = () => {
  const [activeTab, setActiveTab] = useState<MergeCenterTab>('quick');

  // Auto duplicates state
  const [searchInput, setSearchInput] = useState('');
  const [debouncedSearch, setDebouncedSearch] = useState('');
  const [pageIdx, setPageIdx] = useState(0);
  const [selectedMasters, setSelectedMasters] = useState<Record<string, string>>({});
  const [confirmKey, setConfirmKey] = useState<string | null>(null);

  // Manual merge basket state (persists across searches & tab switches)
  const [manualBasket, setManualBasket] = useState<DuplicateProductItem[]>([]);
  const [manualMasterId, setManualMasterId] = useState<string>('');
  const [confirmModalState, setConfirmModalState] = useState<ConfirmModalState | null>(null);

  useEffect(() => {
    const timer = setTimeout(() => {
      setDebouncedSearch(searchInput.trim());
      setPageIdx(0);
    }, 300);
    return () => clearTimeout(timer);
  }, [searchInput]);

  const { data, isLoading, isFetching, isError, refetch } = useDuplicateProductGroups({
    search: debouncedSearch,
    limit: PAGE_SIZE,
    offset: pageIdx * PAGE_SIZE,
  });

  const mergeMutation = useMergeDuplicateProduct();
  const batchMergeMutation = useMergeProductsBatch();

  const groups = data?.groups ?? [];
  const totalGroups = data?.total_groups ?? 0;
  const totalPages = Math.max(1, Math.ceil(totalGroups / PAGE_SIZE));

  const getMasterId = (group: DuplicateProductGroup): string => {
    const key = `${group.norm_pn}::${group.norm_brand}::${group.category_name ?? ''}`;
    const chosen = selectedMasters[key];
    if (chosen && group.items.some(i => i.id === chosen)) return chosen;
    return group.items[0]?.id ?? '';
  };

  const handleConfirmMerge = async (masterId: string, duplicateId: string) => {
    try {
      await mergeMutation.mutateAsync({ masterId, duplicateId });
      setConfirmKey(null);
    } catch {
      // Handled via mutation onError toast
    }
  };

  const handleToggleManualItem = (item: DuplicateProductItem) => {
    setManualBasket(prev => {
      const exists = prev.some(i => i.id === item.id);
      if (exists) {
        const next = prev.filter(i => i.id !== item.id);
        if (manualMasterId === item.id) {
          setManualMasterId(next[0]?.id ?? '');
        }
        return next;
      }
      const next = [...prev, item];
      if (!manualMasterId || !next.some(i => i.id === manualMasterId)) {
        setManualMasterId(next[0].id);
      }
      return next;
    });
  };

  const handleRemoveManualItem = (id: string) => {
    setManualBasket(prev => {
      const next = prev.filter(i => i.id !== id);
      if (manualMasterId === id) {
        setManualMasterId(next[0]?.id ?? '');
      }
      return next;
    });
  };

  const handleClearManualBasket = () => {
    setManualBasket([]);
    setManualMasterId('');
  };

  const handleTransferGroupToManual = (group: DuplicateProductGroup) => {
    const groupMasterId = getMasterId(group);
    setManualBasket(prev => {
      const byId = new Map<string, DuplicateProductItem>();
      prev.forEach(item => byId.set(item.id, item));
      group.items.forEach(item => byId.set(item.id, item));
      return Array.from(byId.values());
    });
    setManualMasterId(prevId => prevId || groupMasterId || group.items[0]?.id || '');
    setActiveTab('manual');
  };

  const handleExecuteBatchMerge = async (payload: {
    masterId: string;
    duplicateIds: string[];
    overrides: MergeProductOverrides;
  }) => {
    try {
      await batchMergeMutation.mutateAsync(payload);
      if (confirmModalState?.source === 'manual') {
        const mergedIds = new Set(payload.duplicateIds);
        setManualBasket(prev => prev.filter(i => !mergedIds.has(i.id)));
      }
      setConfirmModalState(null);
    } catch {
      // Handled via mutation onError toast
    }
  };

  let runningRowNum = pageIdx * PAGE_SIZE;

  return (
    <div className="flex h-full w-full flex-col overflow-hidden bg-[var(--app-bg)] p-2 md:p-3">
      <div className="flex h-full w-full flex-col gap-2 overflow-hidden">
        {/* Compact Full-Width Header with Mode Tabs */}
        <div className="flex flex-none flex-wrap items-center justify-between gap-2 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-2 shadow-2xs">
          <div className="flex items-center gap-2.5">
            <div className="flex h-9 w-9 shrink-0 items-center justify-center rounded-lg bg-orange-100 text-orange-700 dark:bg-orange-950/50 dark:text-orange-400">
              <GitMerge size={18} />
            </div>
            <div>
              <h2 className="text-sm font-black leading-tight text-[var(--app-text)]">
                مركز مراجعة ودمج الأصناف (الدمج اليدوي والتكرارات التلقائية)
              </h2>
              <p className="mt-0.5 text-[11px] font-semibold text-[var(--app-text-secondary)]">
                دمج يدوي مرن برقم القطعة والاسم والشركة والمقاس والأرقام البديلة، أو مراجعة المجموعات المكررة تلقائياً (
                <strong className="font-mono text-xs font-black text-orange-600 dark:text-orange-400">
                  {totalGroups.toLocaleString()}
                </strong>{' '}
                مجموعة).
              </p>
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            {/* Mode Switcher */}
            <div className="flex items-center rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] p-0.5">
              <button
                type="button"
                onClick={() => setActiveTab('quick')}
                className={cn(
                  'inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs font-black transition-all',
                  activeTab === 'quick'
                    ? 'bg-emerald-600 text-white shadow-2xs'
                    : 'text-[var(--app-text-secondary)] hover:text-[var(--app-text)]'
                )}
              >
                <GitMerge size={13} />
                <span>الدمج السريع</span>
              </button>
              <button
                type="button"
                onClick={() => setActiveTab('manual')}
                className={cn(
                  'inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs font-black transition-all',
                  activeTab === 'manual'
                    ? 'bg-orange-600 text-white shadow-2xs'
                    : 'text-[var(--app-text-secondary)] hover:text-[var(--app-text)]'
                )}
              >
                <SlidersHorizontal size={13} />
                <span>البحث المتقدم</span>
                {manualBasket.length > 0 && (
                  <span
                    className={cn(
                      'rounded-full px-1.5 py-0.5 font-mono text-[10px] font-black',
                      activeTab === 'manual'
                        ? 'bg-white/25 text-white'
                        : 'bg-orange-100 text-orange-800 dark:bg-orange-950 dark:text-orange-300'
                    )}
                  >
                    {manualBasket.length}
                  </span>
                )}
              </button>
              <button
                type="button"
                onClick={() => setActiveTab('auto')}
                className={cn(
                  'inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs font-black transition-all',
                  activeTab === 'auto'
                    ? 'bg-orange-600 text-white shadow-2xs'
                    : 'text-[var(--app-text-secondary)] hover:text-[var(--app-text)]'
                )}
              >
                <GitMerge size={13} />
                <span>التكرارات التلقائية</span>
                <span
                  className={cn(
                    'rounded-full px-1.5 py-0.5 font-mono text-[10px] font-black',
                    activeTab === 'auto'
                      ? 'bg-white/25 text-white'
                      : 'bg-slate-200 text-slate-700 dark:bg-slate-800 dark:text-slate-300'
                  )}
                >
                  {totalGroups.toLocaleString()}
                </span>
              </button>
            </div>

            {activeTab === 'auto' && (
              <>
                <div className="relative w-64 max-w-full sm:w-72">
                  <Search
                    size={14}
                    className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-[var(--app-text-secondary)]"
                  />
                  <input
                    type="text"
                    value={searchInput}
                    onChange={e => setSearchInput(e.target.value)}
                    placeholder="بحث برقم القطعة، الشركة، البدائل..."
                    className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] py-1.5 pl-3 pr-9 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none"
                  />
                </div>
                <Button
                  size="sm"
                  variant="outline"
                  onClick={() => {
                    void refetch();
                  }}
                  isLoading={isFetching}
                  leftIcon={<RefreshCw size={14} />}
                >
                  تحديث
                </Button>
              </>
            )}
          </div>
        </div>

        {/* Tab Body */}
        {activeTab === 'quick' ? (
          <QuickProductMergeTab
            isSubmitting={batchMergeMutation.isPending}
            onQuickMerge={async ({ master, duplicates }) => {
              await batchMergeMutation.mutateAsync({
                masterId: master.id,
                duplicateIds: duplicates.map(d => d.id),
                overrides: {},
              });
            }}
            onOpenDetailedConfirm={(items, masterId) => {
              setConfirmModalState({
                source: 'manual',
                items,
                initialMasterId: masterId,
              });
            }}
          />
        ) : activeTab === 'manual' ? (
          <ManualProductMergeTab
            selectedItems={manualBasket}
            masterId={manualMasterId}
            onToggleItem={handleToggleManualItem}
            onSetMasterId={setManualMasterId}
            onRemoveItem={handleRemoveManualItem}
            onClearSelection={handleClearManualBasket}
            onOpenConfirmModal={() => {
              if (manualBasket.length < 2) return;
              setConfirmModalState({
                source: 'manual',
                items: manualBasket,
                initialMasterId: manualMasterId || manualBasket[0].id,
              });
            }}
          />
        ) : (
          <>
            {/* Concise Technical Safety Strip */}
            <div className="flex flex-none items-center gap-2 rounded-lg border border-amber-300/80 bg-amber-50/90 px-3 py-1.5 text-[11px] font-semibold text-amber-950 dark:border-amber-800/60 dark:bg-amber-950/30 dark:text-amber-200">
              <AlertTriangle size={14} className="shrink-0 text-amber-600 dark:text-amber-400" />
              <div className="truncate sm:whitespace-normal">
                <strong>تنبيه فني:</strong> راجع عمود <strong>المقاس</strong> (
                <span dir="ltr" className="font-mono font-bold">
                  STD / 0.25 / 0.50 / 75 / 100
                </span>
                ) و<strong>الشركة الصانعة</strong> والأرقام البديلة قبل الدمج. يمكنك دمج المجموعة كاملة أو نقلها لتبويب «الدمج اليدوي».
              </div>
            </div>

            {/* Auto-Detected Duplicate Groups Table */}
            <div className="flex min-h-0 flex-1 flex-col overflow-hidden rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-xs">
              {isLoading ? (
                <div className="flex flex-1 flex-col items-center justify-center gap-3 p-10">
                  <Loader2 size={30} className="animate-spin text-orange-600" />
                  <p className="text-xs font-bold text-[var(--app-text-secondary)]">
                    جاري فحص ومطابقة الأصناف حسب رقم القطعة والشركة الصانعة...
                  </p>
                </div>
              ) : isError ? (
                <div className="flex flex-1 flex-col items-center justify-center gap-3 p-8 text-center">
                  <p className="text-xs font-bold text-rose-600">
                    تعذر تحميل مجموعات الأصناف المكررة. يرجى المحاولة مرة أخرى.
                  </p>
                  <Button
                    size="sm"
                    variant="primary"
                    onClick={() => {
                      void refetch();
                    }}
                  >
                    إعادة المحاولة
                  </Button>
                </div>
              ) : groups.length === 0 ? (
                <div className="flex flex-1 flex-col items-center justify-center gap-2 p-10 text-center">
                  <CheckCircle2 size={36} className="text-emerald-600" />
                  <h3 className="text-sm font-black text-[var(--app-text)]">
                    لا توجد أصناف مكررة مطابقة للبحث
                  </h3>
                  <p className="text-xs text-[var(--app-text-secondary)]">
                    جميع الأصناف متطابقة الرقم والشركة منظمة حالياً — يمكنك استخدام «الدمج اليدوي» لدمج أصناف مختلفة الأسماء أو الأرقام البديلة.
                  </p>
                </div>
              ) : (
                <div className="custom-scrollbar min-h-0 flex-1 overflow-auto">
                  <table className="w-full min-w-[1280px] border-collapse text-right text-xs">
                    <thead className="sticky top-0 z-20 bg-[var(--app-surface)] shadow-xs">
                      <tr className="border-b-2 border-[var(--app-border)] text-[11px] font-black">
                        <th className="w-10 border-l border-[var(--app-border)] px-2 py-2.5 text-center">
                          #
                        </th>
                        <th className="w-14 border-l border-[var(--app-border)] px-2 py-2.5 text-center">
                          الرئيسي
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
                        <th className="min-w-[165px] border-l border-[var(--app-border)] px-2.5 py-2.5">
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
                        <th className="w-36 px-2.5 py-2.5 text-center">الإجراء</th>
                      </tr>
                    </thead>

                    <tbody>
                      {groups.map((group, gIdx) => {
                        const groupKey = `${group.norm_pn}::${group.norm_brand}::${group.category_name ?? ''}`;
                        const masterId = getMasterId(group);
                        const isSamePnBrand = group.norm_pn === group.norm_brand;
                        const groupNumber = pageIdx * PAGE_SIZE + gIdx + 1;

                        const resolvedSizes = group.items.map(resolveDisplaySize);
                        const distinctNonEmptySizes = new Set(
                          resolvedSizes.map(s => s.value.toUpperCase()).filter(v => v !== '—')
                        );
                        const hasSizeConflict = distinctNonEmptySizes.size > 1;

                        return (
                          <React.Fragment key={groupKey}>
                            {/* Excel Group Separator Row */}
                            <tr className="border-y-2 border-orange-300/70 bg-orange-50/75 dark:border-orange-900/60 dark:bg-orange-950/25">
                              <td colSpan={13} className="px-3 py-1.5">
                                <div className="flex flex-wrap items-center justify-between gap-2">
                                  <div className="flex flex-wrap items-center gap-2">
                                    <span className="inline-flex h-5 min-w-[24px] items-center justify-center rounded bg-orange-600 px-1.5 font-mono text-[11px] font-black text-white">
                                      #{groupNumber}
                                    </span>
                                    {group.category_name && (
                                      <span className="rounded border border-emerald-300 bg-emerald-50 px-2 py-0.5 text-xs font-black text-emerald-900 dark:border-emerald-800 dark:bg-emerald-950/60 dark:text-emerald-200">
                                        التصنيف: {group.category_name}
                                      </span>
                                    )}
                                    <span className="inline-flex items-center gap-1 rounded border border-orange-300 bg-white px-2 py-0.5 font-mono text-xs font-black text-slate-950 dark:border-orange-800 dark:bg-slate-900 dark:text-orange-200">
                                      <Package size={12} className="text-orange-600" />
                                      {group.norm_pn.toUpperCase()}
                                    </span>
                                    <span className="rounded border border-indigo-200 bg-indigo-50 px-2 py-0.5 text-xs font-black text-indigo-950 dark:border-indigo-800 dark:bg-indigo-950/60 dark:text-indigo-200">
                                      الشركة: {group.norm_brand}
                                    </span>
                                    <span className="text-[11px] font-extrabold text-slate-700 dark:text-slate-300">
                                      ({group.group_count} أصناف متطابقة)
                                    </span>
                                    {hasSizeConflict && (
                                      <span className="inline-flex items-center gap-1 rounded border border-rose-300 bg-rose-100 px-2 py-0.5 text-[11px] font-black text-rose-800 dark:border-rose-800 dark:bg-rose-950/60 dark:text-rose-200">
                                        <Ruler size={11} />
                                        تنبيه: اختلاف مقاسات داخل المجموعة!
                                      </span>
                                    )}
                                    {isSamePnBrand && (
                                      <span className="inline-flex items-center gap-1 rounded border border-amber-300 bg-amber-100 px-2 py-0.5 text-[11px] font-bold text-amber-900 dark:border-amber-800 dark:bg-amber-950/50 dark:text-amber-200">
                                        <AlertTriangle size={11} />
                                        رقم القطعة مكتوب في خانة الشركة — راجع الماركة الفعلية
                                      </span>
                                    )}
                                  </div>

                                  <div className="flex flex-wrap items-center gap-1.5">
                                    <button
                                      type="button"
                                      onClick={() => handleTransferGroupToManual(group)}
                                      className="inline-flex items-center gap-1 rounded-md border border-slate-300 bg-white px-2 py-1 text-[10px] font-black text-slate-800 transition-colors hover:bg-slate-100 dark:border-slate-700 dark:bg-slate-900 dark:text-slate-200 dark:hover:bg-slate-800"
                                      title="نقل هذه المجموعة إلى سلة الدمج اليدوي لإضافة أصناف أخرى أو تعديل البيانات"
                                    >
                                      <ArrowRightLeft size={11} />
                                      نقل للدمج اليدوي
                                    </button>
                                    {group.items.length >= 2 && (
                                      <button
                                        type="button"
                                        onClick={() =>
                                          setConfirmModalState({
                                            source: 'auto',
                                            items: group.items,
                                            initialMasterId: masterId,
                                          })
                                        }
                                        className="inline-flex items-center gap-1 rounded-md bg-orange-600 px-2.5 py-1 text-[10px] font-black text-white shadow-2xs transition-colors hover:bg-orange-700"
                                      >
                                        <GitMerge size={11} />
                                        دمج الكل ({group.items.length - 1}) في الرئيسي
                                      </button>
                                    )}
                                  </div>
                                </div>
                              </td>
                            </tr>

                            {/* Excel Item Rows */}
                            {group.items.map((item, itemIdx) => {
                              runningRowNum += 1;
                              const isMaster = item.id === masterId;
                              const rowConfirmKey = `${masterId}::${item.id}`;
                              const isConfirming = confirmKey === rowConfirmKey;
                              const isBusy =
                                mergeMutation.isPending &&
                                mergeMutation.variables?.duplicateId === item.id;
                              const sizeInfo = resolvedSizes[itemIdx];
                              const altTokens = splitAlternativeNumbers(item.alternative_numbers);

                              return (
                                <tr
                                  key={item.id}
                                  className={cn(
                                    'border-b border-[var(--app-border)] transition-colors',
                                    isMaster
                                      ? 'bg-emerald-50/60 dark:bg-emerald-950/20'
                                      : itemIdx % 2 === 1
                                        ? 'bg-[var(--app-zebra)] hover:bg-orange-50/40 dark:hover:bg-slate-800/60'
                                        : 'bg-[var(--app-surface)] hover:bg-orange-50/40 dark:hover:bg-slate-800/60'
                                  )}
                                >
                                  <td className="border-l border-[var(--app-border)] px-2 py-2 text-center font-mono text-[11px] font-bold text-[var(--app-text-secondary)]">
                                    {runningRowNum}
                                  </td>
                                  <td className="border-l border-[var(--app-border)] px-2 py-2 text-center">
                                    <input
                                      type="radio"
                                      name={`master-${groupKey}`}
                                      checked={isMaster}
                                      onChange={() => {
                                        setSelectedMasters(prev => ({
                                          ...prev,
                                          [groupKey]: item.id,
                                        }));
                                        setConfirmKey(null);
                                      }}
                                      aria-label={`اعتماد ${item.name_ar} كصنف رئيسي`}
                                      className="h-4 w-4 cursor-pointer accent-orange-600"
                                    />
                                  </td>
                                  <td className="border-l border-[var(--app-border)] px-3 py-2">
                                    <div className="flex items-start gap-1.5">
                                      <EntityInfoDot
                                        type="product"
                                        id={item.id}
                                        label={item.name_ar}
                                        size="xs"
                                        className="mt-0.5 shrink-0"
                                      />
                                      <div className="min-w-0">
                                        <div className="text-[13px] font-black leading-snug text-slate-950 dark:text-white">
                                          {item.name_ar}
                                        </div>
                                        {isMaster && (
                                          <span className="mt-0.5 inline-flex items-center gap-1 rounded bg-emerald-100 px-1.5 py-0.5 text-[10px] font-black text-emerald-800 dark:bg-emerald-950/60 dark:text-emerald-300">
                                            <ShieldCheck size={11} />
                                            الصنف الرئيسي المعتمد (سيبقى)
                                          </span>
                                        )}
                                      </div>
                                    </div>
                                  </td>
                                  <td
                                    className="border-l border-[var(--app-border)] bg-orange-50/45 px-3 py-2 text-center font-mono text-[13px] font-black tracking-wide text-slate-950 dark:bg-orange-950/20 dark:text-orange-200"
                                    dir="ltr"
                                  >
                                    {item.part_number || '—'}
                                  </td>
                                  <td className="border-l border-[var(--app-border)] bg-indigo-50/40 px-3 py-2 text-center text-[13px] font-black text-indigo-950 dark:bg-indigo-950/20 dark:text-indigo-200">
                                    {item.brand || '—'}
                                  </td>
                                  <td
                                    className={cn(
                                      'border-l border-[var(--app-border)] px-2.5 py-2 text-center font-mono text-[13px] font-black',
                                      sizeInfo.value !== '—'
                                        ? 'bg-amber-50/65 text-amber-950 dark:bg-amber-950/25 dark:text-amber-200'
                                        : 'text-[var(--app-text-secondary)]'
                                    )}
                                    dir="ltr"
                                    title={
                                      sizeInfo.inferred
                                        ? 'مستخرج تلقائياً من اسم القطعة'
                                        : 'المقاس المسجل في بطاقة الصنف'
                                    }
                                  >
                                    {sizeInfo.value}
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
                                      <span className="text-[11px] text-[var(--app-text-secondary)]">
                                        —
                                      </span>
                                    )}
                                  </td>
                                  <td
                                    className="border-l border-[var(--app-border)] px-2.5 py-2 text-center font-mono text-[11px] font-bold text-[var(--app-text-secondary)]"
                                    dir="ltr"
                                  >
                                    {item.sku}
                                  </td>
                                  <td
                                    className="border-l border-[var(--app-border)] px-2.5 py-2 text-center font-mono text-xs font-extrabold text-slate-900 dark:text-slate-100"
                                    dir="ltr"
                                  >
                                    {formatCurrency(item.sale_price)}
                                  </td>
                                  <td
                                    className="border-l border-[var(--app-border)] px-2.5 py-2 text-center font-mono text-xs font-semibold text-[var(--app-text-secondary)]"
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
                                        {item.stock_by_branch.map((sb, idx) => (
                                          <span
                                            key={idx}
                                            className="rounded border border-emerald-200 bg-emerald-50 px-1.5 py-0.5 text-[10px] font-extrabold text-emerald-800 dark:border-emerald-800/60 dark:bg-emerald-950/40 dark:text-emerald-300"
                                          >
                                            {sb.branch_name}:{' '}
                                            <span className="font-mono font-black">{sb.quantity}</span>
                                          </span>
                                        ))}
                                      </div>
                                    ) : (
                                      <span className="font-mono text-[11px] font-bold text-[var(--app-text-secondary)]">
                                        0
                                      </span>
                                    )}
                                  </td>
                                  <td className="px-2.5 py-2 text-center">
                                    {isMaster ? (
                                      <span className="inline-flex items-center gap-1 rounded-md border border-emerald-300 bg-emerald-100 px-2.5 py-1 text-[11px] font-black text-emerald-800 dark:border-emerald-800 dark:bg-emerald-950/50 dark:text-emerald-300">
                                        <ShieldCheck size={12} />
                                        الرئيسي
                                      </span>
                                    ) : isConfirming ? (
                                      <div className="flex items-center justify-center gap-1">
                                        <button
                                          type="button"
                                          disabled={mergeMutation.isPending}
                                          onClick={() => {
                                            void handleConfirmMerge(masterId, item.id);
                                          }}
                                          className="rounded-md bg-emerald-600 px-2.5 py-1 text-[11px] font-black text-white shadow-2xs hover:bg-emerald-700 disabled:opacity-50"
                                        >
                                          {isBusy ? '...' : 'تأكيد'}
                                        </button>
                                        <button
                                          type="button"
                                          disabled={mergeMutation.isPending}
                                          onClick={() => setConfirmKey(null)}
                                          className="rounded-md border border-[var(--app-border)] bg-[var(--app-surface)] px-2 py-1 text-[11px] font-bold text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]"
                                        >
                                          إلغاء
                                        </button>
                                      </div>
                                    ) : (
                                      <button
                                        type="button"
                                        disabled={mergeMutation.isPending}
                                        onClick={() => setConfirmKey(rowConfirmKey)}
                                        className="inline-flex items-center gap-1 rounded-lg border border-orange-300 bg-orange-50 px-2.5 py-1 text-[11px] font-black text-orange-800 transition-colors hover:bg-orange-600 hover:text-white disabled:opacity-50 dark:border-orange-800 dark:bg-orange-950/40 dark:text-orange-300 dark:hover:bg-orange-600 dark:hover:text-white"
                                      >
                                        <GitMerge size={12} />
                                        دمج في الرئيسي
                                      </button>
                                    )}
                                  </td>
                                </tr>
                              );
                            })}
                          </React.Fragment>
                        );
                      })}
                    </tbody>
                  </table>
                </div>
              )}

              {/* Pinned Bottom Pagination Bar */}
              {totalGroups > PAGE_SIZE && (
                <div className="flex flex-none items-center justify-between border-t border-[var(--app-border)] bg-[var(--app-surface)] px-4 py-2 text-xs">
                  <span className="font-bold text-[var(--app-text-secondary)]">
                    صفحة <strong className="font-mono text-[var(--app-text)]">{pageIdx + 1}</strong> من{' '}
                    <strong className="font-mono text-[var(--app-text)]">{totalPages}</strong> (إجمالي{' '}
                    <strong className="font-mono text-orange-600 dark:text-orange-400">
                      {totalGroups.toLocaleString()}
                    </strong>{' '}
                    مجموعة)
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
          </>
        )}
      </div>

      {/* Shared Manual / Batch Merge Review Modal */}
      {confirmModalState && (
        <ManualMergeConfirmModal
          isOpen={true}
          items={confirmModalState.items}
          initialMasterId={confirmModalState.initialMasterId}
          isSubmitting={batchMergeMutation.isPending}
          onClose={() => {
            if (!batchMergeMutation.isPending) setConfirmModalState(null);
          }}
          onConfirm={handleExecuteBatchMerge}
        />
      )}
    </div>
  );
};

export default DuplicateProductsMergeView;
