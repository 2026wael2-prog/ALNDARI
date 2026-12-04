// قائمة إجراءات "..." لبطاقات القوائم على الهاتف: تجمع الأزرار الصغيرة في ورقة سفلية
// بأهداف لمس كبيرة، وتفصل زر الحذف في آخرها. أزرار البطاقة الأصلية تبقى على الشاشات الأكبر.
import { useState } from 'react';
import type { FC, MouseEvent, ReactNode } from 'react';
import { createPortal } from 'react-dom';
import { MoreVertical } from 'lucide-react';

export interface CardAction {
  label: string;
  icon: ReactNode;
  onClick: (e: MouseEvent<HTMLButtonElement>) => void;
  danger?: boolean;
  disabled?: boolean;
}

interface Props {
  actions: CardAction[];
  title?: string;
}

export const CardActionsMenu: FC<Props> = ({ actions, title }) => {
  const [open, setOpen] = useState(false);
  const normal = actions.filter(a => a.danger !== true);
  const danger = actions.filter(a => a.danger === true);

  const run = (a: CardAction, e: MouseEvent<HTMLButtonElement>): void => {
    setOpen(false);
    a.onClick(e);
  };

  const row = (a: CardAction): ReactNode => (
    <button
      key={a.label}
      type="button"
      disabled={a.disabled === true}
      onClick={e => { run(a, e); }}
      className={`flex min-h-[44px] w-full items-center gap-3 rounded-lg px-3 text-sm font-bold disabled:opacity-40 ${
        a.danger === true
          ? 'text-rose-600 hover:bg-rose-50 dark:text-rose-400'
          : 'text-[var(--app-text)] hover:bg-[var(--app-surface-hover)]'
      }`}
    >
      {a.icon}
      <span>{a.label}</span>
    </button>
  );

  return (
    <>
      <button
        type="button"
        data-kebab=""
        aria-label="المزيد من الإجراءات"
        title="المزيد"
        onClick={e => {
          e.stopPropagation();
          setOpen(true);
        }}
        className="inline-flex min-h-[32px] min-w-[32px] items-center justify-center rounded-md text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)] sm:hidden"
      >
        <MoreVertical size={16} />
      </button>
      {open &&
        createPortal(
          <div
            className="fixed inset-0 z-[9999] flex items-end bg-black/40"
            dir="rtl"
            onClick={e => {
              e.stopPropagation();
              setOpen(false);
            }}
          >
            <div
              role="menu"
              className="w-full rounded-t-2xl border-t border-[var(--app-border)] bg-[var(--app-surface)] p-2 pb-6 shadow-2xl"
              onClick={e => { e.stopPropagation(); }}
            >
              {title !== undefined && (
                <div className="px-3 py-2 text-xs font-extrabold text-[var(--app-text-muted)]">{title}</div>
              )}
              {normal.map(row)}
              {danger.length > 0 && (
                <div className="mt-2 border-t border-[var(--app-border)] pt-2">{danger.map(row)}</div>
              )}
              <button
                type="button"
                onClick={() => { setOpen(false); }}
                className="mt-2 min-h-[44px] w-full rounded-lg bg-[var(--app-bg)] text-sm font-bold text-[var(--app-text-secondary)]"
              >
                إغلاق
              </button>
            </div>
          </div>,
          document.body
        )}
    </>
  );
};

export default CardActionsMenu;
