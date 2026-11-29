import { useState, type FC } from 'react';
import { LayoutGrid, Table2 } from 'lucide-react';
import { cn } from '../../core/utils';

export type DataViewMode = 'table' | 'cards';

/**
 * Defaults to 'cards' on mobile (< 768px) and 'table' (Excel) on desktop (>= 768px).
 */
export function useResponsiveViewMode(): [DataViewMode, (mode: DataViewMode) => void] {
  const [mode, setMode] = useState<DataViewMode>(() =>
    typeof window !== 'undefined' && window.innerWidth < 768 ? 'cards' : 'table'
  );
  return [mode, setMode];
}

interface ViewModeToggleProps {
  mode: DataViewMode;
  onChange: (mode: DataViewMode) => void;
  className?: string | undefined;
}

export const ViewModeToggle: FC<ViewModeToggleProps> = ({ mode, onChange, className }) => (
  <div
    role="group"
    aria-label="طريقة العرض"
    className={cn(
      'inline-flex items-center rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] p-0.5 shadow-2xs',
      className
    )}
  >
    <button
      type="button"
      onClick={() => { onChange('table'); }}
      aria-pressed={mode === 'table'}
      title="عرض جدول إكسل"
      className={cn(
        'inline-flex items-center gap-1 rounded-md px-2 py-1 text-xs font-extrabold transition-all',
        mode === 'table'
          ? 'bg-blue-600 text-white shadow-xs'
          : 'text-[var(--app-text-secondary)] hover:text-[var(--app-text)]'
      )}
    >
      <Table2 size={13} />
      <span className="hidden sm:inline">جدول</span>
    </button>
    <button
      type="button"
      onClick={() => { onChange('cards'); }}
      aria-pressed={mode === 'cards'}
      title="عرض بطائق (3 في الصف)"
      className={cn(
        'inline-flex items-center gap-1 rounded-md px-2 py-1 text-xs font-extrabold transition-all',
        mode === 'cards'
          ? 'bg-indigo-600 text-white shadow-xs'
          : 'text-[var(--app-text-secondary)] hover:text-[var(--app-text)]'
      )}
    >
      <LayoutGrid size={13} />
      <span className="hidden sm:inline">بطائق</span>
    </button>
  </div>
);

export default ViewModeToggle;
