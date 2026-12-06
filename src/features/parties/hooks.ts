import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { partiesService } from './service';
import { useAuthStore } from '../auth/store';
import { useFeedbackStore } from '../feedback/store';
import type { PartyFormData, PartyType, Party, PartyView } from './types';
import { useMemo, useState, useCallback, useEffect } from 'react';
import { assertPermission } from '../../core/hooks/usePermission';
import { syncStore } from '../../core/lib/sync-store';
import { buildQueryScopeMeta } from '../../core/lib/queryHelpers';
import { partyCache } from './lib/party-cache';

import { filterPartiesSmart } from '../../core/utils/partySearch';
import { invalidateByPreset } from '../../lib/invalidation';
import { useBranchFilter } from '../branches/hooks/useBranchFilter';
import { useCustomerBranchScope } from '../branches/hooks/useCustomerBranchScope';

export const useCustomers = (searchTerm = '', options?: { allBranches?: boolean }) =>
  useParties('customer', searchTerm, options);
export const useSuppliers = (searchTerm = '', options?: { allBranches?: boolean }) =>
  useParties('supplier', searchTerm, options);

export const useParties = (
  type: PartyType,
  searchTerm = '',
  options?: { allBranches?: boolean }
) => {
  const { user } = useAuthStore();
  const companyId = user?.company_id;
  const { branchId: activeBranchId } = useBranchFilter();
  const { branchId: customerBranchId } = useCustomerBranchScope();
  const branchId = options?.allBranches
    ? null
    : type === 'customer' || type === 'supplier' || type === 'both' || type === 'all'
      ? customerBranchId
      : (activeBranchId ?? customerBranchId);

  const expectedScope = buildQueryScopeMeta(companyId, branchId).scopeToken;
  const query = useQuery({
    queryKey: ['parties', companyId, type, branchId],
    meta: buildQueryScopeMeta(companyId, branchId),
    queryFn: async () => {
      if (!companyId) return [];
      const data = await partiesService.getParties(companyId, type, branchId);
      partyCache.set(companyId, type, data, branchId);
      return data;
    },
    enabled: !!companyId,
    // ⚡ استخدام placeholderData مع إرجاع undefined عند خلو الكاش أو تبديل الفرع بدلاً من initialData: []
    placeholderData: (prev, prevQuery) => {
      const prevScope = (prevQuery?.meta as { scopeToken?: string } | undefined)?.scopeToken;
      if (prev && prev.length > 0 && prevScope === expectedScope) return prev;
      if (!companyId) return undefined;
      const cached = partyCache.get(companyId, type, branchId);
      return cached.length > 0 ? cached : undefined;
    },
    staleTime: 1000 * 60 * 5, // 5 minutes
    refetchOnWindowFocus: false,
  });

  const [debouncedSearch, setDebouncedSearch] = useState(searchTerm);

  useEffect(() => {
    if (!searchTerm) {
      setDebouncedSearch('');
      return;
    }
    const timer = setTimeout(() => {
      setDebouncedSearch(searchTerm);
    }, 200);
    return () => clearTimeout(timer);
  }, [searchTerm]);

  const filteredData = useMemo(() => {
    const data = query.data || [];
    if (!debouncedSearch) return data;
    return filterPartiesSmart(data, debouncedSearch);
  }, [query.data, debouncedSearch]);

  const stats = useMemo(() => {
    return partiesService.calculateStats(query.data || [], type);
  }, [query.data, type]);

  return { ...query, data: filteredData, stats };
};

export const useCategories = (type: PartyType) => {
  const { user } = useAuthStore();
  const { branchId: activeBranchId } = useBranchFilter();
  const { branchId: customerBranchId } = useCustomerBranchScope();
  const scopedBranchId = type === 'customer' ? customerBranchId : activeBranchId;
  return useQuery({
    queryKey: ['party_categories', user?.company_id, type, scopedBranchId],
    queryFn: () =>
      user?.company_id
        ? partiesService.getCategoriesWithStats(user.company_id, type, scopedBranchId)
        : Promise.resolve([]),
    enabled: !!user?.company_id,
    select: data => (Array.isArray(data) ? data : []),
  });
};

export const useStatement = (
  partyId: string | null,
  type: PartyType,
  options?: { startDate?: string; endDate?: string; currencyCode?: string }
) => {
  const { user } = useAuthStore();
  const companyId = user?.company_id;
  const { branchId } = useBranchFilter();
  const { branchId: customerBranchId } = useCustomerBranchScope();
  const scopedBranchId = type === 'customer' ? customerBranchId : (branchId ?? customerBranchId);
  return useQuery({
    queryKey: [
      'party_statement_v4',
      partyId,
      companyId,
      scopedBranchId,
      options?.startDate,
      options?.endDate,
      options?.currencyCode,
    ],
    queryFn: () =>
      partyId && companyId
        ? partiesService.getStatement(partyId, type, { ...options, branchId: scopedBranchId }, companyId)
        : Promise.resolve([]),
    enabled: !!partyId && !!companyId,
  });
};

export const usePartyMutations = (type: PartyType) => {
  const queryClient = useQueryClient();
  const { user } = useAuthStore();
  const { showToast } = useFeedbackStore();
  const { branchId } = useBranchFilter();
  const { branchId: customerBranchId } = useCustomerBranchScope();
  const scopedBranchId = type === 'customer' ? customerBranchId : branchId;

  const saveParty = useMutation({
    mutationFn: async ({ data, id }: { data: PartyFormData; id?: string }) => {
      if (!user?.company_id) throw new Error('Authentication required');
      return partiesService.saveParty(user.company_id, data, id, scopedBranchId);
    },
    onSuccess: () => {
      // Read the *current* user instead of the render-closure value: if the user
      // logged out/in between render and callback, invalidate the right key.
      const currentUser = useAuthStore.getState().user;
      partyCache.clearAll();
      queryClient.invalidateQueries({ queryKey: ['parties', currentUser?.company_id] });
      invalidateByPreset(queryClient, 'party');
      showToast('تم حفظ البيانات بنجاح', 'success');
    },
    onError: (
      err: Error & { status?: number },
      variables: { data: PartyFormData; id?: string }
    ) => {
      // If it's a network error, enqueue for offline processing. Use the current
      // auth state so we never sync under a stale company_id after logout.
      const currentUser = useAuthStore.getState().user;
      if (!navigator.onLine || err.message?.includes('Failed to fetch') || err.status === 0) {
        syncStore.enqueue({
          mutationKey: ['parties', 'save'],
          variables: {
            ...variables.data,
            branch_id:
              (variables.data as { branch_id?: string | null })?.branch_id ||
              scopedBranchId ||
              null,
            id: variables.id,
            company_id: currentUser?.company_id,
            type,
          },
        });
        showToast(
          'تم الحفظ محلياً (وضع عدم الاتصال). سيتم المزامنة تلقائياً عند عودة الإنترنت.',
          'info'
        );
        return;
      }
      showToast('خطأ في حفظ البيانات', 'error', err);
    },
  });

  const deleteParty = useMutation({
    mutationFn: async (id: string) => {
      await assertPermission('customers:delete', 'حذف جهات (عملاء/موردين)');
      return partiesService.deleteParty(id);
    },
    onSuccess: () => {
      const currentUser = useAuthStore.getState().user;
      partyCache.clearAll();
      queryClient.invalidateQueries({ queryKey: ['parties', currentUser?.company_id] });
      invalidateByPreset(queryClient, 'party');
      showToast('تم حذف السجل نهائياً', 'success');
    },
    onError: (err: Error) => {
      showToast(err.message, 'error', err);
    },
  });

  return {
    saveParty: saveParty.mutate,
    deleteParty: deleteParty.mutate,
    isSaving: saveParty.isPending,
  };
};

export const useCategoryMutations = (type: PartyType) => {
  const queryClient = useQueryClient();
  const { user } = useAuthStore();
  const { showToast } = useFeedbackStore();

  const save = useMutation({
    mutationFn: async ({ name, id }: { name: string; id?: string }) => {
      if (!user?.company_id) throw new Error('Auth error');
      return partiesService.saveCategory(user.company_id, { name, type }, id);
    },
    onSuccess: () => {
      const currentUser = useAuthStore.getState().user;
      queryClient.invalidateQueries({
        queryKey: ['party_categories', currentUser?.company_id, type],
      });
      showToast('تم حفظ الفئة بنجاح', 'success');
    },
    onError: (err: Error & { status?: number }, variables: { name: string; id?: string }) => {
      const currentUser = useAuthStore.getState().user;
      if (!navigator.onLine || err.message?.includes('Failed to fetch') || err.status === 0) {
        syncStore.enqueue({
          mutationKey: ['parties', 'save_category'],
          variables: {
            name: variables.name,
            id: variables.id,
            company_id: currentUser?.company_id,
            type,
          },
        });
        showToast('تم حفظ الفئة محلياً (وضع عدم الاتصال).', 'info');
        return;
      }
      showToast(err.message || 'فشل حفظ الفئة', 'error');
    },
  });

  const remove = useMutation({
    mutationFn: async (id: string) => {
      // Parity with deleteParty: category deletion must be permission-protected.
      await assertPermission('customers:delete', 'حذف جهات (عملاء/موردين)');
      return partiesService.deleteCategory(id);
    },
    onSuccess: () => {
      const currentUser = useAuthStore.getState().user;
      queryClient.invalidateQueries({
        queryKey: ['party_categories', currentUser?.company_id, type],
      });
      showToast('تم حذف الفئة', 'info');
    },
    onError: (err: Error) => {
      showToast(err.message || 'لا يمكن حذف هذه الفئة حالياً', 'error');
    },
  });

  return { save: save.mutate, remove: remove.mutate, isSaving: save.isPending };
};

export const usePartySearch = (type: PartyType, query: string) => {
  const { user } = useAuthStore();
  const { branchId: activeBranchId } = useBranchFilter();
  const { branchId: customerBranchId } = useCustomerBranchScope();
  const scopedBranchId = type === 'customer' || type === 'all' ? customerBranchId : activeBranchId;
  return useQuery({
    queryKey: ['party_search', type, query, user?.company_id, scopedBranchId],
    queryFn: () =>
      user?.company_id && query.length > 1
        ? partiesService.search(user.company_id, type, query, scopedBranchId)
        : Promise.resolve([]),
    enabled: !!user?.company_id && query.length > 1,
  });
};

export const usePartiesView = () => {
  const [activeView, setActiveView] = useState<PartyView>('list');
  const [searchTerm, setSearchTerm] = useState('');
  const [isModalOpen, setIsModalOpen] = useState(false);
  const [editingParty, setEditingParty] = useState<Party | null>(null);

  const handleEdit = useCallback((party: Party) => {
    setEditingParty(party);
    setIsModalOpen(true);
  }, []);

  const handleAddNew = useCallback(() => {
    setEditingParty(null);
    setIsModalOpen(true);
  }, []);

  const handleCloseModal = useCallback(() => {
    setIsModalOpen(false);
  }, []);

  return {
    activeView,
    setActiveView,
    searchTerm,
    setSearchTerm,
    isModalOpen,
    editingParty,
    handleEdit,
    handleAddNew,
    handleCloseModal,
  };
};
