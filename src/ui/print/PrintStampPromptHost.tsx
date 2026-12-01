import React, { useEffect, useRef } from 'react';
import { usePrintStampPromptStore, usePrintStampStore } from './printStampStore';

/** Dialog mounted once at the app root. Offers the stamp before every invoice or voucher is printed. */
export const PrintStampPromptHost: React.FC = () => {
  const open = usePrintStampPromptStore(s => s.open);
  const enabled = usePrintStampStore(s => s.enabled);
  const setEnabled = usePrintStampStore(s => s.setEnabled);
  const primaryRef = useRef<HTMLButtonElement>(null);
  const secondaryRef = useRef<HTMLButtonElement>(null);

  const finish = (proceed: boolean, withStamp?: boolean) => {
    const { resolve } = usePrintStampPromptStore.getState();
    usePrintStampPromptStore.setState({ open: false, resolve: null });
    if (proceed && withStamp !== undefined) setEnabled(withStamp);
    if (!resolve) return;
    if (!proceed) {
      resolve(false);
      return;
    }
    // Let the sheets re-render with or without the stamp before the print dialog or PDF capture starts.
    window.setTimeout(() => {
      resolve(true);
    }, 180);
  };

  useEffect(() => {
    if (!open) return;
    (enabled ? primaryRef : secondaryRef).current?.focus();
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') finish(false);
    };
    window.addEventListener('keydown', onKey);
    return () => {
      window.removeEventListener('keydown', onKey);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  if (!open) return null;

  return (
    <div
      className="no-print fixed inset-0 z-[10000] flex items-center justify-center bg-black/50 p-4"
      role="dialog"
      aria-modal="true"
      aria-label="إضافة الختم"
      dir="rtl"
      data-testid="print-stamp-prompt"
      onClick={() => {
        finish(false);
      }}
    >
      <div
        className="w-full max-w-xs rounded-2xl bg-white p-5 text-center shadow-2xl dark:bg-slate-900"
        onClick={e => {
          e.stopPropagation();
        }}
      >
        <img
          src="/assets/alnadary-stamp.png"
          alt=""
          className="mx-auto mb-2 h-14 w-auto object-contain"
          draggable={false}
        />
        <div className="mb-1 text-base font-black text-slate-900 dark:text-white">إضافة الختم؟</div>
        <div className="mb-4 text-xs font-bold text-slate-500 dark:text-slate-400">
          اختر قبل الطباعة أو التصدير
        </div>
        <div className="flex flex-col gap-2">
          <button
            ref={primaryRef}
            type="button"
            onClick={() => {
              finish(true, true);
            }}
            className="rounded-xl bg-blue-600 px-4 py-2.5 text-sm font-black text-white shadow-xs hover:bg-blue-700 active:scale-95"
          >
            مع الختم
          </button>
          <button
            ref={secondaryRef}
            type="button"
            onClick={() => {
              finish(true, false);
            }}
            className="rounded-xl border border-slate-300 bg-white px-4 py-2.5 text-sm font-black text-slate-700 hover:bg-slate-50 active:scale-95 dark:border-slate-600 dark:bg-slate-800 dark:text-slate-200"
          >
            بدون ختم
          </button>
          <button
            type="button"
            onClick={() => {
              finish(false);
            }}
            className="px-4 py-1.5 text-xs font-bold text-slate-400 hover:text-slate-600"
          >
            إلغاء
          </button>
        </div>
      </div>
    </div>
  );
};

export default PrintStampPromptHost;
