import React, { useEffect, useState } from 'react';
import {
  Loader2,
  ScanLine,
  Upload,
  Camera,
  FileSpreadsheet,
  ClipboardPaste,
  Sparkles,
  Zap,
  ShieldCheck,
} from 'lucide-react';
import { cn } from '../../../core/utils';
import type { ExtractionQualityMode, ImportProgressStage } from '../types';

interface SmartImportUploadZoneProps {
  mode: 'invoice' | 'inventory';
  isProcessing: boolean;
  progressStage: ImportProgressStage;
  qualityMode: ExtractionQualityMode;
  onQualityModeChange: (mode: ExtractionQualityMode) => void;
  onFilesSelected: (files: File[]) => void;
  fileInputRef: React.RefObject<HTMLInputElement | null>;
}

const STAGE_STEPS: Array<{ key: ImportProgressStage; label: string }> = [
  { key: 'preprocessing', label: 'تجهيز وضغط الملفات' },
  { key: 'extracting', label: 'استخراج الأصناف بالذكاء الاصطناعي' },
  { key: 'verifying', label: 'التدقيق الحسابي' },
  { key: 'matching', label: 'مطابقة المورد والأصناف' },
];

export const SmartImportUploadZone: React.FC<SmartImportUploadZoneProps> = ({
  mode,
  isProcessing,
  progressStage,
  qualityMode,
  onQualityModeChange,
  onFilesSelected,
  fileInputRef,
}) => {
  const [isDragging, setIsDragging] = useState(false);

  // Clipboard Ctrl+V support for direct WhatsApp/screenshot pasting
  useEffect(() => {
    const handlePaste = (e: ClipboardEvent) => {
      if (isProcessing) return;
      const items = e.clipboardData?.items;
      if (!items) return;
      const pastedFiles: File[] = [];
      for (let i = 0; i < items.length; i++) {
        const item = items[i];
        if (item && item.kind === 'file') {
          const f = item.getAsFile();
          if (f) pastedFiles.push(f);
        }
      }
      if (pastedFiles.length > 0) {
        e.preventDefault();
        onFilesSelected(pastedFiles);
      }
    };
    window.addEventListener('paste', handlePaste);
    return () => window.removeEventListener('paste', handlePaste);
  }, [isProcessing, onFilesSelected]);

  const handleDrop = (e: React.DragEvent<HTMLDivElement>) => {
    e.preventDefault();
    setIsDragging(false);
    if (isProcessing) return;
    const dropped = Array.from(e.dataTransfer.files ?? []);
    if (dropped.length > 0) {
      onFilesSelected(dropped);
    }
  };

  const activeStageIndex = STAGE_STEPS.findIndex(s => s.key === progressStage);

  return (
    <div className="flex flex-1 flex-col items-center justify-center gap-3 p-2 md:p-4">
      {/* Quality Mode Switcher */}
      <div className="flex items-center gap-1.5 rounded-xl border border-slate-200 bg-white p-1 shadow-xs dark:border-slate-800 dark:bg-slate-900">
        <button
          type="button"
          disabled={isProcessing}
          onClick={() => onQualityModeChange('fast')}
          className={cn(
            'flex items-center gap-1.5 rounded-lg px-3 py-1.5 text-xs font-black transition-all',
            qualityMode === 'fast'
              ? 'bg-blue-600 text-white shadow-sm'
              : 'text-slate-600 hover:bg-slate-100 dark:text-slate-300 dark:hover:bg-slate-800'
          )}
        >
          <Zap size={13} />
          <span>سريع وذكي (Gemini Vision + DeepSeek V3)</span>
        </button>
        <button
          type="button"
          disabled={isProcessing}
          onClick={() => onQualityModeChange('high_accuracy')}
          className={cn(
            'flex items-center gap-1.5 rounded-lg px-3 py-1.5 text-xs font-black transition-all',
            qualityMode === 'high_accuracy'
              ? 'bg-indigo-600 text-white shadow-sm'
              : 'text-slate-600 hover:bg-slate-100 dark:text-slate-300 dark:hover:bg-slate-800'
          )}
        >
          <ShieldCheck size={13} />
          <span>دقة قصوى للخط اليدوي (Gemini Pro + DeepSeek R1)</span>
        </button>
      </div>

      {/* Drop / Upload Area */}
      <div
        onClick={() => !isProcessing && fileInputRef.current?.click()}
        onDragOver={e => {
          e.preventDefault();
          if (!isProcessing) setIsDragging(true);
        }}
        onDragLeave={() => setIsDragging(false)}
        onDrop={handleDrop}
        className={cn(
          'group relative flex min-h-[260px] w-full max-w-2xl cursor-pointer flex-col items-center justify-center overflow-hidden rounded-2xl border-2 border-dashed bg-[var(--app-surface)] p-5 shadow-xl shadow-blue-500/5 transition-all md:min-h-[320px]',
          isProcessing
            ? 'cursor-wait border-blue-500 bg-blue-50/10'
            : isDragging
              ? 'scale-[1.01] border-blue-500 bg-blue-50/40 dark:bg-blue-950/20'
              : 'border-slate-300 hover:border-blue-500 hover:bg-slate-50/60 dark:border-slate-700 dark:hover:bg-slate-900/60'
        )}
      >
        {isProcessing ? (
          <div className="flex w-full max-w-md flex-col items-center gap-4">
            <div className="relative">
              <div className="absolute inset-0 animate-ping rounded-full bg-blue-500 opacity-20" />
              <Loader2 size={46} className="relative z-10 animate-spin text-blue-600" />
            </div>
            <div className="text-center">
              <h3 className="text-base font-black text-slate-900 dark:text-white">
                جاري التحليل الذكي للفاتورة...
              </h3>
              <p className="mt-1 text-[11px] font-bold text-slate-500">
                {qualityMode === 'high_accuracy'
                  ? 'يعمل بوضع الدقة القصوى (Gemini 3.8 Flash للصور / DeepSeek R1 للجداول)'
                  : 'يعمل بالوضع السريع (Gemini 3.5 Flash Lite للصور / DeepSeek V3 للجداول)'}
              </p>
            </div>

            {/* Live Progress Stepper */}
            <div className="grid w-full grid-cols-2 gap-1.5 sm:grid-cols-4">
              {STAGE_STEPS.map((st, idx) => {
                const isDone = activeStageIndex > idx;
                const isCurrent = activeStageIndex === idx;
                return (
                  <div
                    key={st.key}
                    className={cn(
                      'rounded-lg border px-2 py-1.5 text-center text-[10px] font-bold transition-all',
                      isDone
                        ? 'border-emerald-300 bg-emerald-50 text-emerald-700 dark:border-emerald-800 dark:bg-emerald-950/30 dark:text-emerald-300'
                        : isCurrent
                          ? 'border-blue-400 bg-blue-50 text-blue-700 dark:border-blue-700 dark:bg-blue-950/40 dark:text-blue-300'
                          : 'border-slate-200 bg-slate-50 text-slate-400 dark:border-slate-800 dark:bg-slate-900'
                    )}
                  >
                    {st.label}
                  </div>
                );
              })}
            </div>
          </div>
        ) : (
          <>
            <div className="mb-3 flex h-14 w-14 items-center justify-center rounded-2xl border border-blue-200 bg-blue-50 text-blue-600 transition-transform group-hover:scale-105 dark:border-blue-900 dark:bg-blue-950/40">
              <ScanLine size={28} />
            </div>
            <h3 className="text-lg font-black text-slate-900 dark:text-white">
              {mode === 'invoice' ? 'الاستيراد الذكي لفاتورة المشتريات' : 'الاستيراد الذكي للأصناف'}
            </h3>
            <p className="mt-1 max-w-md text-center text-xs font-semibold text-slate-500 dark:text-slate-400">
              اسحب وأفلت صور الفاتورة (صفحة أو عدة صفحات)، أو ملف PDF أو Excel/CSV، أو الصق صورة مباشرة بـ{' '}
              <kbd className="rounded border border-slate-300 bg-slate-100 px-1.5 py-0.5 font-mono text-[10px] font-black text-slate-700 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-200">
                Ctrl+V
              </kbd>
            </p>

            {/* Quick Capability Badges */}
            <div className="mt-4 flex flex-wrap items-center justify-center gap-2 text-[10px] font-bold text-slate-600 dark:text-slate-300">
              <span className="inline-flex items-center gap-1 rounded-full border border-slate-200 bg-slate-50 px-2.5 py-1 dark:border-slate-700 dark:bg-slate-800">
                <Upload size={11} className="text-blue-500" /> صور متعددة / PDF
              </span>
              <span className="inline-flex items-center gap-1 rounded-full border border-slate-200 bg-slate-50 px-2.5 py-1 dark:border-slate-700 dark:bg-slate-800">
                <FileSpreadsheet size={11} className="text-emerald-500" /> Excel / CSV
              </span>
              <span className="inline-flex items-center gap-1 rounded-full border border-slate-200 bg-slate-50 px-2.5 py-1 dark:border-slate-700 dark:bg-slate-800">
                <ClipboardPaste size={11} className="text-amber-500" /> لصق من واتساب (Ctrl+V)
              </span>
              <span className="inline-flex items-center gap-1 rounded-full border border-slate-200 bg-slate-50 px-2.5 py-1 dark:border-slate-700 dark:bg-slate-800">
                <Camera size={11} className="text-indigo-500" /> كاميرا الجوال
              </span>
              <span className="inline-flex items-center gap-1 rounded-full border border-slate-200 bg-slate-50 px-2.5 py-1 dark:border-slate-700 dark:bg-slate-800">
                <Sparkles size={11} className="text-purple-500" /> مطابقة تلقائية للأصناف والمورد
              </span>
            </div>
          </>
        )}

        <input
          ref={fileInputRef}
          type="file"
          multiple
          accept="image/*,.pdf,.xlsx,.xls,.csv,.txt"
          className="hidden"
          onChange={e => {
            const list = Array.from(e.target.files ?? []);
            if (list.length > 0) {
              onFilesSelected(list);
            }
            e.target.value = '';
          }}
          disabled={isProcessing}
        />
      </div>
    </div>
  );
};

export default SmartImportUploadZone;
