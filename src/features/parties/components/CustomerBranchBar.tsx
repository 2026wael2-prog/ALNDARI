import React from 'react';
import { Building2, Lock } from 'lucide-react';
import type { PartyType } from '../types';
import { useCustomerBranchScope } from '../../branches/hooks/useCustomerBranchScope';
import { cn } from '../../../core/utils';

interface CustomerBranchBarProps {
  partyType: PartyType;
}

/**
 * CustomerBranchBar
 *
 * شريط عزل عملاء الفروع:
 * - يعرض فروع الشركة المستقلة عند تصفح «العملاء» بدون خيار «جميع الفروع».
 * - يتيح للمالك/المدير العام التبديل بين الفروع لمشاهدة عملاء كل فرع على حدة.
 * - للموظف/مدير الفرع المقيد: يعرض شارة الفرع النشط المقفل فقط.
 */
export const CustomerBranchBar: React.FC<CustomerBranchBarProps> = ({ partyType }) => {
  const { branchId, branchName, canSwitchBranches, activeBranches, selectCustomerBranch } =
    useCustomerBranchScope();

  if (
    !['customer', 'supplier', 'both'].includes(partyType) ||
    activeBranches.length === 0
  ) {
    return null;
  }

  const scopeLabel =
    partyType === 'customer'
      ? 'عملاء الفرع:'
      : partyType === 'supplier'
        ? 'موردو الفرع:'
        : 'أطراف الفرع:';

  return (
    <div
      className="flex flex-wrap items-center justify-between gap-2 border-b border-gray-200/80 bg-white/80 px-3 py-1.5 text-xs dark:border-slate-800 dark:bg-slate-900/70"
      aria-label="نطاق فرع الأطراف"
    >
      <div className="flex flex-wrap items-center gap-1.5">
        <span className="inline-flex items-center gap-1 text-[11px] font-bold text-slate-500 dark:text-slate-400">
          <Building2 size={13} className="text-emerald-600 dark:text-emerald-400" />
          <span>{scopeLabel}</span>
        </span>

        {canSwitchBranches && activeBranches.length > 1 ? (
          <div className="flex flex-wrap items-center gap-1" role="tablist" aria-label="فروع العملاء">
            {activeBranches.map(branch => {
              const isSelected = branch.id === branchId;
              return (
                <button
                  key={branch.id}
                  type="button"
                  role="tab"
                  aria-selected={isSelected}
                  onClick={() => {
                    selectCustomerBranch(branch.id, branch.name);
                  }}
                  className={cn(
                    'rounded-lg px-2.5 py-1 text-[11px] font-bold transition-all',
                    isSelected
                      ? 'bg-emerald-600 text-white shadow-xs'
                      : 'border border-gray-200 bg-gray-50 text-slate-700 hover:border-emerald-300 hover:bg-emerald-50/70 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-300 dark:hover:border-emerald-700 dark:hover:bg-emerald-950/30'
                  )}
                >
                  {branch.name}
                </button>
              );
            })}
          </div>
        ) : (
          <span className="inline-flex items-center gap-1 rounded-lg border border-emerald-200 bg-emerald-50 px-2.5 py-0.5 text-[11px] font-bold text-emerald-700 dark:border-emerald-900/60 dark:bg-emerald-950/40 dark:text-emerald-300">
            <Lock size={11} />
            <span>{branchName || activeBranches.find(b => b.id === branchId)?.name || 'الفرع النشط'}</span>
          </span>
        )}
      </div>

      <span className="hidden text-[10px] font-semibold text-slate-400 sm:inline">
        عزل تام — يتم عرض أطراف الفرع المحدد فقط
      </span>
    </div>
  );
};

export default CustomerBranchBar;
