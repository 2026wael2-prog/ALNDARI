import React, { useState } from 'react';
import {
  ZoomIn,
  ZoomOut,
  RotateCw,
  RotateCcw,
  ChevronRight,
  ChevronLeft,
  FileSpreadsheet,
  FileText,
  X,
} from 'lucide-react';
import type { PreparedDocumentAsset } from '../types';

interface InvoicePreviewPaneProps {
  assets: PreparedDocumentAsset[];
  onClose: () => void;
}

export const InvoicePreviewPane: React.FC<InvoicePreviewPaneProps> = ({ assets, onClose }) => {
  const [activeIdx, setActiveIdx] = useState(0);
  const [zoom, setZoom] = useState(1);
  const [rotation, setRotation] = useState(0);

  if (assets.length === 0) return null;
  const current = assets[Math.min(activeIdx, assets.length - 1)]!;

  return (
    <div className="flex h-full min-h-[380px] flex-col overflow-hidden rounded-2xl border border-slate-200 bg-slate-900 text-white shadow-inner dark:border-slate-800">
      {/* Toolbar */}
      <div className="flex shrink-0 items-center justify-between gap-2 border-b border-slate-800 bg-slate-950/90 px-3 py-1.5">
        <div className="flex min-w-0 items-center gap-2">
          <span className="truncate text-[11px] font-bold text-slate-200">
            {current.fileName}
          </span>
          {assets.length > 1 && (
            <div className="flex items-center gap-1 rounded-lg bg-slate-800 px-1.5 py-0.5 text-[10px] font-bold">
              <button
                type="button"
                disabled={activeIdx === 0}
                onClick={() => setActiveIdx(i => Math.max(0, i - 1))}
                className="p-0.5 text-slate-300 hover:text-white disabled:opacity-30"
                title="الصفحة السابقة"
              >
                <ChevronRight size={12} />
              </button>
              <span className="font-mono">
                {activeIdx + 1}/{assets.length}
              </span>
              <button
                type="button"
                disabled={activeIdx === assets.length - 1}
                onClick={() => setActiveIdx(i => Math.min(assets.length - 1, i + 1))}
                className="p-0.5 text-slate-300 hover:text-white disabled:opacity-30"
                title="الصفحة التالية"
              >
                <ChevronLeft size={12} />
              </button>
            </div>
          )}
        </div>

        <div className="flex items-center gap-1">
          {current.kind === 'image' && (
            <>
              <button
                type="button"
                onClick={() => setZoom(z => Math.max(0.5, Math.round((z - 0.25) * 100) / 100))}
                className="rounded p-1 text-slate-300 hover:bg-slate-800 hover:text-white"
                title="تصغير"
              >
                <ZoomOut size={13} />
              </button>
              <span className="min-w-[36px] text-center font-mono text-[10px] font-bold text-slate-300">
                {Math.round(zoom * 100)}%
              </span>
              <button
                type="button"
                onClick={() => setZoom(z => Math.min(3, Math.round((z + 0.25) * 100) / 100))}
                className="rounded p-1 text-slate-300 hover:bg-slate-800 hover:text-white"
                title="تكبير"
              >
                <ZoomIn size={13} />
              </button>
              <button
                type="button"
                onClick={() => setRotation(r => (r + 90) % 360)}
                className="rounded p-1 text-slate-300 hover:bg-slate-800 hover:text-white"
                title="تدوير 90°"
              >
                <RotateCw size={13} />
              </button>
              <button
                type="button"
                onClick={() => {
                  setZoom(1);
                  setRotation(0);
                }}
                className="rounded p-1 text-slate-300 hover:bg-slate-800 hover:text-white"
                title="إعادة ضبط"
              >
                <RotateCcw size={13} />
              </button>
            </>
          )}
          <button
            type="button"
            onClick={onClose}
            className="rounded p-1 text-slate-400 hover:bg-slate-800 hover:text-white"
            title="إخفاء المعاينة"
          >
            <X size={13} />
          </button>
        </div>
      </div>

      {/* Viewport */}
      <div className="flex flex-1 items-center justify-center overflow-auto bg-slate-900 p-3">
        {current.kind === 'image' && current.dataUrl ? (
          <img
            src={current.dataUrl}
            alt={current.fileName}
            style={{
              transform: `scale(${zoom}) rotate(${rotation}deg)`,
              transformOrigin: 'center center',
            }}
            className="max-h-full max-w-full rounded object-contain shadow-xl transition-transform duration-150"
          />
        ) : current.kind === 'pdf' && current.dataUrl ? (
          <div className="flex flex-col items-center gap-2 text-center text-slate-300">
            <FileText size={40} className="text-rose-400" />
            <p className="text-xs font-bold">{current.fileName}</p>
            <p className="text-[10px] text-slate-400">
              ملف PDF جاهز — تم تحليله مباشرة عبر Gemini Vision
            </p>
          </div>
        ) : (
          <div className="flex h-full w-full flex-col gap-2 overflow-auto text-right">
            <div className="flex items-center gap-2 text-emerald-400">
              <FileSpreadsheet size={16} />
              <span className="text-xs font-bold">معاينة نص ملف Excel / CSV</span>
            </div>
            <pre
              dir="auto"
              className="flex-1 overflow-auto rounded-lg bg-slate-950 p-2.5 font-mono text-[10px] leading-relaxed text-slate-300"
            >
              {(current.textContent ?? '').slice(0, 4000)}
            </pre>
          </div>
        )}
      </div>
    </div>
  );
};

export default InvoicePreviewPane;
