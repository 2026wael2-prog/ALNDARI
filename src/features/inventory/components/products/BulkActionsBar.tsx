import type React from 'react';
import { Copy, GitMerge, Send, Trash2, X } from 'lucide-react';

interface BulkActionsBarProps {
  selectedCount: number;
  onClear: () => void;
  onCopy: () => void;
  onSend: () => void;
  onDelete: () => void;
  onMerge?: (() => void) | undefined;
}

const BulkActionButtons: React.FC<Omit<BulkActionsBarProps, 'onClear'>> = ({
  selectedCount,
  onCopy,
  onSend,
  onDelete,
  onMerge,
}) => (
  <div className="flex flex-wrap items-center gap-2">
    {onMerge !== undefined && selectedCount >= 2 && (
      <button type="button" onClick={onMerge} className="flex items-center gap-1.5 rounded bg-orange-600 px-3 py-1.5 text-xs font-black text-white shadow-sm transition-colors hover:bg-orange-700">
        <GitMerge size={14} /> دمج المحدد ({selectedCount})
      </button>
    )}
    <button type="button" onClick={onCopy} className="flex items-center gap-1.5 rounded border border-emerald-200 bg-emerald-50 px-3 py-1.5 text-xs font-bold text-emerald-700 transition-colors hover:bg-emerald-100 dark:border-emerald-800 dark:bg-emerald-900/30 dark:text-emerald-400">
      <Copy size={14} /> نسخ للنص
    </button>
    <button type="button" onClick={onSend} className="flex items-center gap-1.5 rounded border border-indigo-200 bg-indigo-50 px-3 py-1.5 text-xs font-bold text-indigo-700 transition-colors hover:bg-indigo-100 dark:border-indigo-800 dark:bg-indigo-900/30 dark:text-indigo-400">
      <Send size={14} /> مشاركة وتس
    </button>
    <button type="button" onClick={onDelete} className="flex items-center gap-1.5 rounded bg-rose-600 px-3 py-1.5 text-xs font-bold text-white shadow-sm transition-colors hover:bg-rose-700">
      <Trash2 size={14} /> حذف المحدد
    </button>
  </div>
);

const BulkActionsBar: React.FC<BulkActionsBarProps> = ({
  selectedCount,
  onClear,
  onCopy,
  onSend,
  onDelete,
  onMerge,
}) => {
  if (selectedCount === 0) return null;
  return (
    <div className="animate-in slide-in-from-top-4 absolute left-0 right-0 top-0 z-50 mx-2 mt-2 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-blue-200 bg-[var(--app-surface)] p-3 shadow-[0_4px_20px_-4px_rgba(0,0,0,0.1)] duration-300 dark:border-blue-900/50">
      <div className="flex items-center gap-3">
        <span className="rounded bg-blue-50 px-2 py-1 text-sm font-bold text-blue-600 dark:bg-blue-900/30 dark:text-blue-400">
          تم تحديد {selectedCount} منتج
        </span>
        <button type="button" onClick={onClear} className="flex items-center gap-1 text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">
          <X size={14} /> إلغاء التحديد
        </button>
      </div>
      <BulkActionButtons selectedCount={selectedCount} onCopy={onCopy} onSend={onSend} onDelete={onDelete} onMerge={onMerge} />
    </div>
  );
};

export default BulkActionsBar;
