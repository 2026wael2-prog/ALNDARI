import { useEffect, useMemo, useState, type Dispatch, type FC, type SetStateAction } from 'react';
import {
  AlertTriangle,
  ArrowLeftRight,
  CheckCircle2,
  GitMerge,
  Loader2,
  Package,
  Plus,
  Search,
  ShieldCheck,
  Sparkles,
  X,
} from 'lucide-react';
import { cn, formatCurrency } from '../../../../core/utils';
import type { DuplicateProductItem } from '../../api/productMergeApi';
import { useManualMergeProductSearch } from '../../hooks/useProductDuplicates';
import { detectMergeConflicts, resolveDisplaySize } from './productMergeUtils';

interface QuickProductMergeTabProps {
  isSubmitting: boolean;
  onQuickMerge: (payload: {
    master: DuplicateProductItem;
    duplicates: DuplicateProductItem[];
  }) => Promise<void>;
  onOpenDetailedConfirm: (items: DuplicateProductItem[], masterId: string) => void;
}

const useDebounced = (value: string, delay = 260): string => {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    const id = setTimeout(() => { setDebounced(value.trim()); }, delay);
    return () => { clearTimeout(id); };
  }, [value, delay]);
  return debounced;
};

const ProductPickRow: FC<{
  item: DuplicateProductItem;
  actionLabel: string;
  accent: 'emerald' | 'orange';
  onPick: (item: DuplicateProductItem) => void;
}> = ({ item, actionLabel, accent, onPick }) => {
  const sizeInfo = resolveDisplaySize(item);
  return (
    <button
      type="button"
      onClick={() => { onPick(item); }}
      className={cn(
        'flex w-full items-center justify-between gap-2 rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-2 text-right transition-all',
        accent === 'emerald'
          ? 'hover:border-emerald-400 hover:bg-emerald-50/60 dark:hover:bg-emerald-950/30'
          : 'hover:border-orange-400 hover:bg-orange-50/60 dark:hover:bg-orange-950/30'
      )}
    >
      <div className="min-w-0 flex-1">
        <div className="truncate text-xs font-extrabold text-[var(--app-text)]">{item.name_ar}</div>
        <div className="mt-0.5 flex flex-wrap items-center gap-1.5 text-[10px] font-bold text-[var(--app-text-secondary)]">
          {item.part_number !== '' && (
            <span dir="ltr" className="rounded bg-blue-50 px-1.5 py-0.5 font-mono text-blue-700 dark:bg-blue-950/50 dark:text-blue-300">
              {item.part_number}
            </span>
          )}
          {item.brand !== '' && <span className="rounded bg-slate-100 px-1.5 py-0.5 dark:bg-slate-800">{item.brand}</span>}
          {sizeInfo.value !== '—' && (
            <span dir="ltr" className="rounded bg-amber-50 px-1.5 py-0.5 font-mono text-amber-800 dark:bg-amber-950/50 dark:text-amber-300">
              {sizeInfo.value}
            </span>
          )}
          <span className="font-mono text-emerald-700 dark:text-emerald-400">مخزون: {item.total_stock}</span>
        </div>
      </div>
      <span className={cn('inline-flex shrink-0 items-center gap-1 rounded-md px-2 py-1 text-[11px] font-black text-white', accent === 'emerald' ? 'bg-emerald-600' : 'bg-orange-600')}>
        <Plus size={12} /> {actionLabel}
      </span>
    </button>
  );
};

const SelectedMasterBox: FC<{ master: DuplicateProductItem; onClear: () => void }> = ({ master, onClear }) => {
  const sz = resolveDisplaySize(master);
  return (
    <div className="rounded-xl border-2 border-emerald-400 bg-emerald-50/75 p-3 dark:border-emerald-700 dark:bg-emerald-950/30">
      <div className="flex items-start justify-between gap-2">
        <div className="min-w-0 flex-1">
          <span className="inline-flex items-center gap-1 rounded-md bg-emerald-600 px-2 py-0.5 text-[10px] font-black text-white">
            <ShieldCheck size={11} /> سيبقى فعّالاً (الرئيسي)
          </span>
          <h4 className="mt-1.5 text-sm font-black text-slate-900 dark:text-white">{master.name_ar}</h4>
          <div className="mt-1.5 flex flex-wrap items-center gap-1.5 text-[11px] font-bold">
            {master.part_number !== '' && <span dir="ltr" className="rounded bg-white px-2 py-0.5 font-mono text-blue-700 dark:bg-slate-900 dark:text-blue-300">{master.part_number}</span>}
            {master.brand !== '' && <span className="rounded bg-white px-2 py-0.5 text-indigo-700 dark:bg-slate-900 dark:text-indigo-300">{master.brand}</span>}
            {sz.value !== '—' && <span dir="ltr" className="rounded bg-amber-100 px-2 py-0.5 font-mono text-amber-900 dark:bg-amber-950/60 dark:text-amber-200">مقاس: {sz.value}</span>}
          </div>
        </div>
        <button type="button" onClick={onClear} title="تغيير الصنف الرئيسي" className="rounded-lg border border-emerald-200 bg-white p-1.5 text-slate-500 hover:text-rose-600 dark:border-emerald-800 dark:bg-slate-900">
          <X size={14} />
        </button>
      </div>
      <div className="mt-2.5 grid grid-cols-3 gap-2 border-t border-emerald-200/80 pt-2 text-center dark:border-emerald-900/50">
        <div className="rounded-lg bg-white/80 p-1.5 dark:bg-slate-900/60">
          <div className="text-[10px] font-bold text-slate-500">المخزون</div>
          <div className="font-mono text-sm font-black text-emerald-700 dark:text-emerald-400">{master.total_stock}</div>
        </div>
        <div className="rounded-lg bg-white/80 p-1.5 dark:bg-slate-900/60">
          <div className="text-[10px] font-bold text-slate-500">سعر البيع</div>
          <div dir="ltr" className="font-mono text-xs font-black text-slate-900 dark:text-white">{formatCurrency(master.sale_price, 'SAR')}</div>
        </div>
        <div className="rounded-lg bg-white/80 p-1.5 dark:bg-slate-900/60">
          <div className="text-[10px] font-bold text-slate-500">الفواتير</div>
          <div className="font-mono text-sm font-black text-blue-700 dark:text-blue-400">{master.invoice_count}</div>
        </div>
      </div>
    </div>
  );
};

const QuickMergeSummaryBar: FC<{
  master: DuplicateProductItem;
  duplicates: DuplicateProductItem[];
  isSubmitting: boolean;
  onSwap: () => void;
  onQuickMerge: () => void;
  onOpenDetailed: () => void;
}> = ({ master, duplicates, isSubmitting, onSwap, onQuickMerge, onOpenDetailed }) => {
  const allItems = [master, ...duplicates];
  const conflicts = detectMergeConflicts(allItems);
  const combinedStock = allItems.reduce((sum, i) => sum + i.total_stock, 0);
  const combinedInvoices = allItems.reduce((sum, i) => sum + i.invoice_count, 0);

  return (
    <div className="flex-none rounded-xl border-2 border-orange-400 bg-gradient-to-l from-orange-50 via-amber-50/70 to-emerald-50/60 p-3 shadow-sm dark:border-orange-800 dark:from-orange-950/40 dark:via-slate-900 dark:to-emerald-950/30">
      <div className="flex flex-wrap items-center justify-between gap-2.5">
        <div className="flex flex-wrap items-center gap-2 text-xs font-extrabold">
          <span className="inline-flex items-center gap-1 rounded-lg bg-emerald-600 px-2.5 py-1 text-white">
            <CheckCircle2 size={14} /> المخزون بعد الدمج: <strong className="font-mono">{combinedStock}</strong>
          </span>
          <span className="rounded-lg bg-blue-100 px-2.5 py-1 font-mono text-blue-800 dark:bg-blue-950/60 dark:text-blue-300">
            الفواتير المدمجة: {combinedInvoices}
          </span>
          {conflicts.hasSizeConflict && (
            <span className="inline-flex items-center gap-1 rounded-lg border border-rose-300 bg-rose-100 px-2 py-1 text-[11px] font-black text-rose-800 dark:border-rose-800 dark:bg-rose-950/60 dark:text-rose-200">
              <AlertTriangle size={12} /> اختلاف مقاس ({conflicts.distinctSizes.join(' / ')})
            </span>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-2">
          {duplicates.length === 1 && (
            <button type="button" onClick={onSwap} className="inline-flex items-center gap-1 rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-xs font-extrabold text-slate-700 hover:bg-slate-50 dark:border-slate-700 dark:bg-slate-900 dark:text-slate-200">
              <ArrowLeftRight size={13} /> تبديل
            </button>
          )}
          <button type="button" onClick={onOpenDetailed} className="inline-flex items-center gap-1 rounded-lg border border-orange-300 bg-white px-3 py-1.5 text-xs font-extrabold text-orange-700 hover:bg-orange-50 dark:border-orange-800 dark:bg-slate-900 dark:text-orange-300">
            تعديل البيانات قبل الدمج
          </button>
          <button type="button" disabled={isSubmitting} onClick={onQuickMerge} className="inline-flex items-center gap-1.5 rounded-lg bg-orange-600 px-4 py-1.5 text-xs font-black text-white shadow-sm hover:bg-orange-700 disabled:opacity-50">
            {isSubmitting ? <Loader2 size={14} className="animate-spin" /> : <GitMerge size={14} />}
            دمج فوري الآن ({duplicates.length} ➔ 1)
          </button>
        </div>
      </div>
    </div>
  );
};

const MasterPickerPanel: FC<{
  master: DuplicateProductItem | null;
  query: string;
  debouncedQuery: string;
  isFetching: boolean;
  items: DuplicateProductItem[];
  onQueryChange: (val: string) => void;
  onClearMaster: () => void;
  onPickMaster: (item: DuplicateProductItem) => void;
}> = ({ master, query, debouncedQuery, isFetching, items, onQueryChange, onClearMaster, onPickMaster }) => (
  <div className="flex flex-col gap-2.5 rounded-2xl border-2 border-emerald-200/80 bg-[var(--app-surface)] p-3 shadow-xs dark:border-emerald-900/50">
    <div className="flex items-center justify-between">
      <div className="flex items-center gap-2">
        <span className="flex h-6 w-6 items-center justify-center rounded-full bg-emerald-600 font-mono text-xs font-black text-white">1</span>
        <h3 className="text-sm font-black text-emerald-800 dark:text-emerald-300">الصنف الرئيسي (الذي سيبقى)</h3>
      </div>
      <ShieldCheck size={16} className="text-emerald-600" />
    </div>
    {master !== null ? (
      <SelectedMasterBox master={master} onClear={onClearMaster} />
    ) : (
      <>
        <div className="relative">
          <Search size={14} className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-emerald-600" />
          <input
            type="text"
            value={query}
            onChange={e => { onQueryChange(e.target.value); }}
            placeholder="ابحث بالاسم أو رقم القطعة أو الرقم البديل لاختيار الصنف الرئيسي..."
            className="w-full rounded-xl border border-emerald-300 bg-[var(--app-bg)] py-2 pl-3 pr-9 text-xs font-bold text-[var(--app-text)] focus:border-emerald-500 focus:outline-none focus:ring-2 focus:ring-emerald-500/20 dark:border-emerald-800"
          />
        </div>
        <div className="custom-scrollbar max-h-72 space-y-1.5 overflow-y-auto">
          {isFetching && <div className="flex items-center justify-center gap-2 py-6 text-xs font-bold text-slate-400"><Loader2 size={15} className="animate-spin text-emerald-600" /> جاري البحث...</div>}
          {!isFetching && debouncedQuery === '' && (
            <div className="flex flex-col items-center justify-center gap-1.5 py-8 text-center text-xs font-semibold text-slate-400">
              <Package size={24} className="opacity-40" />
              <span>اكتب اسم القطعة أو رقمها لاختيار الصنف الرئيسي</span>
            </div>
          )}
          {items.map(item => <ProductPickRow key={item.id} item={item} actionLabel="اختيار رئيسي" accent="emerald" onPick={onPickMaster} />)}
        </div>
      </>
    )}
  </div>
);

const DuplicatesPickerPanel: FC<{
  masterSelected: boolean;
  duplicates: DuplicateProductItem[];
  query: string;
  autoSuggestQuery: string;
  isFetching: boolean;
  candidates: DuplicateProductItem[];
  onQueryChange: (val: string) => void;
  onAddDuplicate: (item: DuplicateProductItem) => void;
  onRemoveDuplicate: (id: string) => void;
}> = ({ masterSelected, duplicates, query, autoSuggestQuery, isFetching, candidates, onQueryChange, onAddDuplicate, onRemoveDuplicate }) => (
  <div className="flex flex-col gap-2.5 rounded-2xl border-2 border-orange-200/80 bg-[var(--app-surface)] p-3 shadow-xs dark:border-orange-900/50">
    <div className="flex items-center justify-between">
      <div className="flex items-center gap-2">
        <span className="flex h-6 w-6 items-center justify-center rounded-full bg-orange-600 font-mono text-xs font-black text-white">2</span>
        <h3 className="text-sm font-black text-orange-800 dark:text-orange-300">الأصناف المكررة (تُدمج في الرئيسي)</h3>
      </div>
      {duplicates.length > 0 && <span className="rounded-full bg-orange-100 px-2 py-0.5 font-mono text-xs font-black text-orange-800 dark:bg-orange-950/60 dark:text-orange-300">{duplicates.length} محدد</span>}
    </div>
    {duplicates.length > 0 && (
      <div className="flex flex-wrap gap-1.5">
        {duplicates.map(dup => (
          <div key={dup.id} className="inline-flex items-center gap-1.5 rounded-lg border border-orange-300 bg-orange-50 px-2 py-1 text-xs font-bold text-orange-950 dark:border-orange-800 dark:bg-orange-950/40 dark:text-orange-200">
            <span className="max-w-[160px] truncate">{dup.name_ar}</span>
            <span className="font-mono text-[10px] text-emerald-700 dark:text-emerald-400">({dup.total_stock})</span>
            <button type="button" onClick={() => { onRemoveDuplicate(dup.id); }} className="rounded p-0.5 hover:bg-rose-100 hover:text-rose-600"><X size={12} /></button>
          </div>
        ))}
      </div>
    )}
    <div className="relative">
      <Search size={14} className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-orange-600" />
      <input
        type="text"
        value={query}
        onChange={e => { onQueryChange(e.target.value); }}
        placeholder="ابحث عن الصنف المكرر لدمجه (أو اختر من المقترحات تلقائياً)..."
        className="w-full rounded-xl border border-orange-300 bg-[var(--app-bg)] py-2 pl-3 pr-9 text-xs font-bold text-[var(--app-text)] focus:border-orange-500 focus:outline-none focus:ring-2 focus:ring-orange-500/20 dark:border-orange-800"
      />
    </div>
    {query.trim() === '' && autoSuggestQuery !== '' && (
      <div className="flex items-center gap-1 text-[11px] font-extrabold text-orange-700 dark:text-orange-300">
        <Sparkles size={12} /> <span>أصناف مشابهة مقترحة تلقائياً لـ «{autoSuggestQuery}»:</span>
      </div>
    )}
    <div className="custom-scrollbar max-h-64 space-y-1.5 overflow-y-auto">
      {isFetching && <div className="flex items-center justify-center gap-2 py-6 text-xs font-bold text-slate-400"><Loader2 size={15} className="animate-spin text-orange-600" /> جاري البحث عن المكررات...</div>}
      {!isFetching && candidates.length === 0 && (
        <div className="py-6 text-center text-xs font-semibold text-slate-400">
          {masterSelected ? 'لا توجد أصناف مشابهة — جرّب البحث باسم أو رقم بديل آخر' : 'اختر الصنف الرئيسي أولاً أو ابحث عن أي صنف مكرر'}
        </div>
      )}
      {candidates.map(item => <ProductPickRow key={item.id} item={item} actionLabel="إضافة للدمج" accent="orange" onPick={onAddDuplicate} />)}
    </div>
  </div>
);

interface QuickMergeState {
  master: DuplicateProductItem | null;
  setMaster: (item: DuplicateProductItem | null) => void;
  duplicates: DuplicateProductItem[];
  setDuplicates: Dispatch<SetStateAction<DuplicateProductItem[]>>;
  masterQuery: string;
  setMasterQuery: (v: string) => void;
  dupQuery: string;
  setDupQuery: (v: string) => void;
  debouncedMaster: string;
  autoSuggestQuery: string;
  masterFetching: boolean;
  masterItems: DuplicateProductItem[];
  dupFetching: boolean;
  dupCandidates: DuplicateProductItem[];
  handleSwap: () => void;
}

function useQuickMergeState(): QuickMergeState {
  const [master, setMaster] = useState<DuplicateProductItem | null>(null);
  const [duplicates, setDuplicates] = useState<DuplicateProductItem[]>([]);
  const [masterQuery, setMasterQuery] = useState('');
  const [dupQuery, setDupQuery] = useState('');
  const debouncedMaster = useDebounced(masterQuery);
  const debouncedDup = useDebounced(dupQuery);

  const autoSuggestQuery = useMemo(() => {
    if (debouncedDup !== '' || master === null) return '';
    return master.part_number.trim() !== ''
      ? master.part_number.trim()
      : master.name_ar.trim().split(/\s+/).slice(0, 2).join(' ');
  }, [debouncedDup, master]);

  const masterSearch = useManualMergeProductSearch({ query: debouncedMaster, limit: 15, offset: 0 });
  const dupSearch = useManualMergeProductSearch({ query: debouncedDup !== '' ? debouncedDup : autoSuggestQuery, limit: 20, offset: 0 });
  const excludedIds = useMemo(() => new Set([master?.id ?? '', ...duplicates.map(d => d.id)]), [master, duplicates]);
  const dupCandidates = useMemo(() => (dupSearch.data?.items ?? []).filter(i => !excludedIds.has(i.id)), [dupSearch.data?.items, excludedIds]);

  const handleSwap = (): void => {
    const firstDup = duplicates.at(0);
    if (master === null || duplicates.length !== 1 || firstDup === undefined) return;
    setMaster(firstDup);
    setDuplicates([master]);
  };

  return {
    master, setMaster, duplicates, setDuplicates, masterQuery, setMasterQuery, dupQuery, setDupQuery,
    debouncedMaster, autoSuggestQuery,
    masterFetching: masterSearch.isFetching,
    masterItems: masterSearch.data?.items ?? [],
    dupFetching: dupSearch.isFetching,
    dupCandidates, handleSwap,
  };
}

export const QuickProductMergeTab: FC<QuickProductMergeTabProps> = ({
  isSubmitting,
  onQuickMerge,
  onOpenDetailedConfirm,
}) => {
  const s = useQuickMergeState();
  const runQuickMerge = (): void => {
    if (s.master === null) return;
    void onQuickMerge({ master: s.master, duplicates: s.duplicates }).then(() => {
      s.setDuplicates([]);
      s.setDupQuery('');
    });
  };
  return (
    <div className="flex min-h-0 flex-1 flex-col gap-3 overflow-y-auto pb-4">
      <div className="grid grid-cols-1 gap-3 lg:grid-cols-2">
        <MasterPickerPanel
          master={s.master} query={s.masterQuery} debouncedQuery={s.debouncedMaster}
          isFetching={s.masterFetching} items={s.masterItems} onQueryChange={s.setMasterQuery}
          onClearMaster={() => { s.setMaster(null); s.setMasterQuery(''); }}
          onPickMaster={picked => { s.setMaster(picked); s.setDuplicates(prev => prev.filter(d => d.id !== picked.id)); }}
        />
        <DuplicatesPickerPanel
          masterSelected={s.master !== null} duplicates={s.duplicates} query={s.dupQuery}
          autoSuggestQuery={s.autoSuggestQuery} isFetching={s.dupFetching} candidates={s.dupCandidates}
          onQueryChange={s.setDupQuery}
          onAddDuplicate={picked => { s.setDuplicates(prev => [...prev, picked]); }}
          onRemoveDuplicate={id => { s.setDuplicates(prev => prev.filter(d => d.id !== id)); }}
        />
      </div>
      {s.master !== null && s.duplicates.length > 0 && (
        <QuickMergeSummaryBar
          master={s.master} duplicates={s.duplicates} isSubmitting={isSubmitting} onSwap={s.handleSwap}
          onQuickMerge={runQuickMerge}
          onOpenDetailed={() => { if (s.master !== null) onOpenDetailedConfirm([s.master, ...s.duplicates], s.master.id); }}
        />
      )}
    </div>
  );
};

export default QuickProductMergeTab;
