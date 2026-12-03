import React from 'react';
import { cn } from '@/core/utils';
import type { PartyType } from '../../types';
import {
  STATEMENT_KIND_LEGEND_ORDER,
  getStatementKindByKey,
} from './statementKinds';

interface StatementKindLegendProps {
  partyType?: PartyType;
  className?: string;
}

/** Color key shown above the statement so every row color is self-explanatory. */
export const StatementKindLegend: React.FC<StatementKindLegendProps> = ({
  partyType = 'customer',
  className,
}) => (
  <div
    className={cn(
      'no-print flex flex-wrap items-center gap-x-3 gap-y-1.5 rounded-lg border border-slate-200 bg-white px-3 py-1.5 text-[12px] font-bold text-slate-700 dark:border-slate-700 dark:bg-slate-900 dark:text-slate-200',
      className
    )}
    aria-label="دليل ألوان العمليات"
  >
    <span className="text-slate-500 dark:text-slate-400">دليل الألوان:</span>
    {STATEMENT_KIND_LEGEND_ORDER[partyType].map(k => {
      const kind = getStatementKindByKey(k);
      return (
        <span key={k} className="inline-flex items-center gap-1.5">
          <span className={cn('h-3 w-3 rounded-sm', kind.dotClass)} />
          {kind.label}
        </span>
      );
    })}
  </div>
);
