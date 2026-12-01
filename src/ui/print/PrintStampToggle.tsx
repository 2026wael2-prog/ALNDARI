import type React from 'react';
import { usePrintStampStore } from './printStampStore';

/** Small checkbox pill placed next to the print buttons: adds the company stamp to the printout. */
export const PrintStampToggle: React.FC<{ className?: string }> = ({ className = '' }) => {
  const enabled = usePrintStampStore(s => s.enabled);
  const setEnabled = usePrintStampStore(s => s.setEnabled);
  return (
    <label
      data-testid="print-stamp-toggle"
      className={`no-print inline-flex cursor-pointer select-none items-center gap-1.5 rounded-xl border px-2.5 py-1.5 text-[11px] font-black transition-colors ${
        enabled
          ? 'border-blue-500 bg-blue-50 text-blue-700 dark:bg-blue-950/40 dark:text-blue-300'
          : 'border-slate-300 bg-white text-slate-600 dark:border-slate-600 dark:bg-slate-900 dark:text-slate-300'
      } ${className}`}
      title="إضافة ختم النظاري على الطباعة و PDF"
    >
      <input
        type="checkbox"
        checked={enabled}
        onChange={e => {
          setEnabled(e.target.checked);
        }}
        className="h-3.5 w-3.5 accent-blue-600"
      />
      <span>إضافة الختم</span>
    </label>
  );
};

export default PrintStampToggle;
