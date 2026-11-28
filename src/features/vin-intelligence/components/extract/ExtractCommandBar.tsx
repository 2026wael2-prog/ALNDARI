import type React from 'react';
import { useState } from 'react';
import {
  Search,
  Plus,
  ClipboardPaste,
  FileText,
  SlidersHorizontal,
  Download,
  Upload,
  Share2,
  Sparkles,
  RotateCcw,
  Trash2,
  ExternalLink,
} from 'lucide-react';
import Button from '../../../../ui/base/Button';
import { cn } from '../../../../core/utils';
import { AUTO_PARTS_CATALOGS, openCatalogSearch } from '../../constants/catalogs';
import type { QuickPartTemplate } from '../QuickPartsToolbar';
import type { VehicleInfo } from '../../types';

export interface ExtractCommandBarProps {
  searchQuery: string;
  onSearchQueryChange: (val: string) => void;
  selectedCatalogId: string;
  onCatalogChange: (id: string) => void;
  isSearching: boolean;
  onSearch: () => void;
  vehicle: VehicleInfo | null;
  onAddRow: () => void;
  isBulkPasteOpen: boolean;
  onToggleBulkPaste: () => void;
  selectedCount: number;
  rowsCount: number;
  onOpenQuotation: () => void;
  onImportClick: () => void;
  onExport: () => void;
  onCopyWhatsApp: () => void;
  isImporting: boolean;
  isExporting: boolean;
  templates: QuickPartTemplate[];
  onAddFromTemplate: (tmpl: QuickPartTemplate) => void;
  customVehicleTemplate: string;
  onTemplateChange: (val: string) => void;
  onApplyGeneralization: () => void;
  onResetTemplate: () => void;
  onClearDraft: () => void;
}

const QuickTemplatesStrip: React.FC<{
  templates: QuickPartTemplate[];
  onAdd: (tmpl: QuickPartTemplate) => void;
}> = ({ templates, onAdd }) => (
  <div className="flex flex-wrap items-center gap-1.5">
    <span className="ml-1 text-[11px] font-bold text-slate-500 dark:text-slate-400">
      إضافة سريعة:
    </span>
    {templates.slice(0, 7).map(tmpl => (
      <button
        key={tmpl.base}
        type="button"
        onClick={() => { onAdd(tmpl); }}
        className="rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1 text-[11px] font-bold text-slate-700 transition-colors hover:border-blue-400 hover:text-blue-600 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-200"
      >
        + {tmpl.base}
      </button>
    ))}
  </div>
);

const GeneralizeRow: React.FC<{ props: ExtractCommandBarProps }> = ({ props }) => (
  <div className="flex min-w-[240px] flex-1 items-center gap-1.5">
    <input
      type="text"
      value={props.customVehicleTemplate}
      onChange={e => { props.onTemplateChange(e.target.value); }}
      placeholder="تعميم وصف السيارة على الأسطر (مثال: يارس 2019 مكينة 1.5)"
      className="flex-1 rounded-lg border border-slate-200 bg-slate-50 px-2.5 py-1.5 text-xs font-medium text-slate-800 focus:border-blue-500 focus:outline-none dark:border-slate-700 dark:bg-slate-800 dark:text-slate-100"
    />
    <Button size="sm" variant="outline" onClick={props.onApplyGeneralization} className="rounded-lg text-xs font-bold">
      <Sparkles size={12} className="ml-1 text-amber-500" /> تعميم
    </Button>
    <button
      type="button"
      onClick={props.onResetTemplate}
      title="استعادة الصياغة التلقائية"
      className="rounded-lg border border-slate-200 p-1.5 text-slate-500 hover:text-slate-800 dark:border-slate-700 dark:text-slate-400"
    >
      <RotateCcw size={13} />
    </button>
  </div>
);

const SecondaryActionsRow: React.FC<{ props: ExtractCommandBarProps }> = ({ props }) => (
  <div className="flex flex-wrap items-center gap-1.5">
    <select
      value={props.selectedCatalogId}
      onChange={e => { props.onCatalogChange(e.target.value); }}
      className="rounded-lg border border-slate-200 bg-slate-50 px-2 py-1.5 text-xs font-bold text-slate-700 focus:outline-none dark:border-slate-700 dark:bg-slate-800 dark:text-slate-200"
    >
      {AUTO_PARTS_CATALOGS.map(cat => (
        <option key={cat.id} value={cat.id}>{cat.nameAr}</option>
      ))}
    </select>
    <Button
      size="sm" variant="outline" className="rounded-lg text-xs font-bold"
      onClick={() => { openCatalogSearch(props.selectedCatalogId, props.searchQuery || (props.vehicle?.vinPrefix ?? '')); }}
    >
      <ExternalLink size={12} className="ml-1" /> كتالوج
    </Button>
    <Button size="sm" variant="outline" onClick={props.onImportClick} isLoading={props.isImporting} className="rounded-lg text-xs font-bold">
      <Upload size={12} className="ml-1" /> استيراد
    </Button>
    <Button size="sm" variant="outline" onClick={props.onExport} isLoading={props.isExporting} disabled={props.rowsCount === 0} className="rounded-lg text-xs font-bold">
      <Download size={12} className="ml-1 text-emerald-600" /> Excel
    </Button>
    <Button size="sm" variant="outline" onClick={props.onCopyWhatsApp} disabled={props.rowsCount === 0} className="rounded-lg text-xs font-bold">
      <Share2 size={12} className="ml-1 text-green-600" /> واتساب
    </Button>
    {props.rowsCount > 0 && (
      <Button size="sm" variant="outline" onClick={props.onClearDraft} className="rounded-lg border-rose-200 text-xs font-bold text-rose-600 hover:bg-rose-50 dark:border-rose-900 dark:text-rose-400">
        <Trash2 size={12} className="ml-1" /> مسح
      </Button>
    )}
  </div>
);

const MoreToolsPanel: React.FC<{ props: ExtractCommandBarProps }> = ({ props }) => (
  <div className="space-y-3 border-t border-slate-200/80 pt-3 dark:border-slate-800">
    <QuickTemplatesStrip templates={props.templates} onAdd={props.onAddFromTemplate} />
    <div className="flex flex-wrap items-center justify-between gap-2">
      <GeneralizeRow props={props} />
      <SecondaryActionsRow props={props} />
    </div>
  </div>
);

export const ExtractCommandBar: React.FC<ExtractCommandBarProps> = props => {
  const [toolsOpen, setToolsOpen] = useState(false);

  return (
    <div className="space-y-3 rounded-2xl border border-slate-200 bg-white p-3.5 shadow-sm dark:border-slate-800 dark:bg-slate-900">
      <div className="flex flex-wrap items-center gap-2">
        <div className="relative min-w-[220px] flex-1">
          <Search size={14} className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 text-slate-400" />
          <input
            type="text" value={props.searchQuery}
            onChange={e => { props.onSearchQueryChange(e.target.value); }}
            onKeyDown={e => { if (e.key === 'Enter') props.onSearch(); }}
            placeholder="ابحث برقم القطعة OEM (مثال: 90919-01253)..."
            className="h-9 w-full rounded-xl border border-slate-200 bg-slate-50 pl-3 pr-9 font-mono text-xs font-bold text-slate-800 placeholder:font-sans placeholder:font-normal placeholder:text-slate-400 focus:border-blue-500 focus:bg-white focus:outline-none focus:ring-2 focus:ring-blue-500/15 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-100"
          />
        </div>
        <Button size="sm" variant="secondary" onClick={props.onSearch} isLoading={props.isSearching} disabled={props.searchQuery.trim().length < 3} className="h-9 rounded-xl px-3.5 text-xs font-bold">
          <Search size={13} className="ml-1" /> بحث
        </Button>
        <Button size="sm" variant="primary" onClick={props.onAddRow} className="h-9 rounded-xl bg-blue-600 px-3.5 text-xs font-bold hover:bg-blue-700">
          <Plus size={14} className="ml-1" /> سطر جديد
        </Button>
        <div className="hidden h-6 w-px bg-slate-200 dark:bg-slate-700 sm:block" />
        <Button size="sm" variant="outline" onClick={props.onToggleBulkPaste} className={cn('h-9 rounded-xl px-3 text-xs font-bold', props.isBulkPasteOpen && 'border-blue-400 bg-blue-50 text-blue-700 dark:border-blue-700 dark:bg-blue-950/40 dark:text-blue-300')}>
          <ClipboardPaste size={13} className="ml-1" /> لصق جماعي
        </Button>
        <Button size="sm" variant="outline" onClick={props.onOpenQuotation} disabled={props.selectedCount === 0} className="h-9 rounded-xl border-indigo-200 bg-indigo-50/50 px-3 text-xs font-bold text-indigo-700 hover:bg-indigo-100 dark:border-indigo-800 dark:bg-indigo-950/40 dark:text-indigo-300">
          <FileText size={13} className="ml-1" /> عرض سعر
          {props.selectedCount > 0 && <span className="mr-1 rounded-full bg-indigo-200 px-1.5 text-[10px] font-bold text-indigo-800 dark:bg-indigo-800 dark:text-indigo-100">{props.selectedCount}</span>}
        </Button>
        <Button size="sm" variant="outline" onClick={() => { setToolsOpen(v => !v); }} className={cn('h-9 rounded-xl px-3 text-xs font-bold', toolsOpen && 'border-slate-400 bg-slate-100 text-slate-900 dark:border-slate-600 dark:bg-slate-800 dark:text-white')}>
          <SlidersHorizontal size={13} className="ml-1" /> أدوات
        </Button>
      </div>
      {toolsOpen && <MoreToolsPanel props={props} />}
    </div>
  );
};
