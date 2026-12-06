import { useCallback, useMemo } from 'react';
import { useAuthStore } from '../../auth/store';
import { useBranchFilterStore } from '../store';
import { useBranchFilter } from './useBranchFilter';
import { useBranches } from '../../settings/hooks';
import type { Branch } from '../../settings/types';

/**
 * useCustomerBranchScope
 *
 * Hook مركزي للعزل الصارم لعملاء الفروع عن بعضها البعض:
 * - لا يُرجع `null` (جميع الفروع) أبداً عند توفر فرع للمستخدم أو في الشركة.
 * - حتى للمالك (owner/admin)، إذا كان خيار «جميع الفروع» مفعلاً في المحوّل العام،
 *   يتم تقييد نطاق العملاء تلقائياً بالفرع الافتراضي للمالك أو الفرع الرئيسي.
 * - يتيح للمالك/المدير العام التبديل بين الفروع عبر `selectCustomerBranch`.
 */
export const useCustomerBranchScope = () => {
  const { user } = useAuthStore();
  const { branchId, branchName, canSwitchBranches } = useBranchFilter();
  const branchesQuery = useBranches();
  const branchesData = (branchesQuery as { data?: unknown })?.data;

  const activeBranches = useMemo<Branch[]>(() => {
    const list = Array.isArray(branchesData) ? (branchesData as Branch[]) : [];
    return list.filter(b => b.status === 'active');
  }, [branchesData]);

  const customerBranchId = useMemo<string | null>(() => {
    if (!canSwitchBranches) {
      return user?.branch_id ?? null;
    }
    if (branchId) {
      return branchId;
    }
    const fallbackMain = activeBranches.find(b => b.is_main === true) ?? activeBranches[0];
    return user?.branch_id ?? fallbackMain?.id ?? null;
  }, [canSwitchBranches, branchId, user?.branch_id, activeBranches]);

  const customerBranchName = useMemo<string | null>(() => {
    if (!customerBranchId) return branchName ?? user?.branch_name ?? null;
    const matched = activeBranches.find(b => b.id === customerBranchId);
    return matched?.name ?? branchName ?? user?.branch_name ?? null;
  }, [customerBranchId, activeBranches, branchName, user?.branch_name]);

  const selectCustomerBranch = useCallback(
    (id: string, name: string) => {
      useBranchFilterStore.getState().setActiveBranch(id, name, user?.company_id ?? null);
    },
    [user?.company_id]
  );

  return {
    branchId: customerBranchId,
    branchName: customerBranchName,
    canSwitchBranches,
    activeBranches,
    selectCustomerBranch,
  };
};
