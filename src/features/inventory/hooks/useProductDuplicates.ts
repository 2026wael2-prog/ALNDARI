import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import { useAuthStore } from '../../auth/store';
import { useFeedbackStore } from '../../feedback/store';
import { assertPermission } from '../../../core/hooks/usePermission';
import {
  productMergeApi,
  type ManualMergeSearchParams,
  type MergeProductOverrides,
} from '../api/productMergeApi';

function invalidateAfterProductMerge(queryClient: QueryClient) {
  void queryClient.invalidateQueries({ queryKey: ['duplicate_product_groups'] });
  void queryClient.invalidateQueries({ queryKey: ['manual_merge_products'] });
  void queryClient.invalidateQueries({ queryKey: ['products'] });
  void queryClient.invalidateQueries({ queryKey: ['products_paginated'] });
  void queryClient.invalidateQueries({ queryKey: ['product_stock'] });
  void queryClient.invalidateQueries({ queryKey: ['product_details'] });
  void queryClient.invalidateQueries({ queryKey: ['item_movement'] });
  void queryClient.invalidateQueries({ queryKey: ['inventory_movements_feed'] });
}

export function useDuplicateProductGroups(opts: {
  search?: string | undefined;
  limit?: number | undefined;
  offset?: number | undefined;
}) {
  const companyId = useAuthStore(s => s.user?.company_id) ?? '';
  const limit = opts.limit ?? 20;
  const offset = opts.offset ?? 0;
  const search = opts.search?.trim() || null;

  return useQuery({
    queryKey: ['duplicate_product_groups', companyId, search, limit, offset],
    queryFn: () => productMergeApi.findDuplicateGroups(companyId, { search, limit, offset }),
    enabled: Boolean(companyId),
    staleTime: 60 * 1000,
    placeholderData: prev => prev,
    refetchOnWindowFocus: false,
  });
}

export function useManualMergeProductSearch(
  params: ManualMergeSearchParams & { allowBrowseAll?: boolean | undefined }
) {
  const companyId = useAuthStore(s => s.user?.company_id) ?? '';
  const hasAnyFilter = Boolean(
    params.query?.trim() ||
      params.partNumber?.trim() ||
      params.name?.trim() ||
      params.brand?.trim() ||
      params.size?.trim() ||
      params.alternativeNumber?.trim() ||
      params.onlyWithStock ||
      params.allowBrowseAll
  );

  return useQuery({
    queryKey: [
      'manual_merge_products',
      companyId,
      params.query?.trim() || '',
      params.partNumber?.trim() || '',
      params.name?.trim() || '',
      params.brand?.trim() || '',
      params.size?.trim() || '',
      params.alternativeNumber?.trim() || '',
      Boolean(params.onlyWithStock),
      params.limit ?? 50,
      params.offset ?? 0,
      Boolean(params.allowBrowseAll),
    ],
    queryFn: () => productMergeApi.searchProductsForManualMerge(companyId, params),
    enabled: Boolean(companyId) && hasAnyFilter,
    staleTime: 30 * 1000,
    placeholderData: prev => prev,
    refetchOnWindowFocus: false,
  });
}

export function useMergeDuplicateProduct() {
  const queryClient = useQueryClient();
  const companyId = useAuthStore(s => s.user?.company_id) ?? '';
  const { showToast } = useFeedbackStore();

  return useMutation({
    mutationFn: async ({ masterId, duplicateId }: { masterId: string; duplicateId: string }) => {
      if (!companyId) throw new Error('جلسة العمل منتهية');
      await assertPermission('inventory:update', 'دمج الأصناف المكررة');
      return productMergeApi.mergeProduct(companyId, masterId, duplicateId);
    },
    onSuccess: res => {
      invalidateAfterProductMerge(queryClient);
      const stockMsg =
        res.moved_stock_qty !== 0 ? ` ونقل ${res.moved_stock_qty} وحدة إلى نفس المستودعات` : '';
      const invMsg =
        res.moved_invoice_items > 0 ? ` وربط ${res.moved_invoice_items} بند فاتورة` : '';
      showToast(
        `تم دمج الصنف (${res.duplicate_sku}) في الرئيسي (${res.master_sku}) بنجاح${stockMsg}${invMsg}`,
        'success'
      );
    },
    onError: (err: Error) => {
      showToast(err.message || 'تعذر تنفيذ الدمج', 'error');
    },
  });
}

export function useMergeProductsBatch() {
  const queryClient = useQueryClient();
  const companyId = useAuthStore(s => s.user?.company_id) ?? '';
  const { showToast } = useFeedbackStore();

  return useMutation({
    mutationFn: async ({
      masterId,
      duplicateIds,
      overrides,
    }: {
      masterId: string;
      duplicateIds: string[];
      overrides?: MergeProductOverrides | undefined;
    }) => {
      if (!companyId) throw new Error('جلسة العمل منتهية');
      await assertPermission('inventory:update', 'دمج الأصناف يدوياً');
      return productMergeApi.mergeProductsBatch(companyId, masterId, duplicateIds, overrides);
    },
    onSuccess: res => {
      invalidateAfterProductMerge(queryClient);
      const stockMsg =
        res.moved_stock_qty !== 0 ? ` ونقل ${res.moved_stock_qty} وحدة` : '';
      const invMsg =
        res.moved_invoice_items > 0 ? ` وربط ${res.moved_invoice_items} بند فاتورة` : '';
      showToast(
        `تم دمج ${res.merged_count} صنف في (${res.master_name}) [${res.master_sku}] بنجاح${stockMsg}${invMsg}`,
        'success'
      );
    },
    onError: (err: Error) => {
      showToast(err.message || 'تعذر تنفيذ الدمج اليدوي', 'error');
    },
  });
}
