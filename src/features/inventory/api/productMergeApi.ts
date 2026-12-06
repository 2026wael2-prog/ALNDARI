import { supabase } from '../../../lib/supabaseClient';
import { parseError } from '../../../core/utils/errorUtils';

export interface DuplicateBranchStock {
  branch_name: string;
  warehouse_name: string;
  quantity: number;
}

export interface DuplicateProductItem {
  id: string;
  sku: string;
  name_ar: string;
  part_number: string;
  brand: string;
  size?: string | null | undefined;
  alternative_numbers?: string | null | undefined;
  barcode?: string | null | undefined;
  origin_country?: string | null | undefined;
  category_name?: string | null | undefined;
  sale_price: number;
  cost_price: number;
  total_stock: number;
  invoice_count: number;
  stock_by_branch: DuplicateBranchStock[];
}

export interface DuplicateProductGroup {
  norm_pn: string;
  norm_brand: string;
  category_name?: string | null | undefined;
  group_count: number;
  items: DuplicateProductItem[];
}

export interface DuplicateGroupsResponse {
  total_groups: number;
  limit: number;
  offset: number;
  groups: DuplicateProductGroup[];
}

export interface ManualMergeSearchParams {
  query?: string | undefined;
  partNumber?: string | undefined;
  name?: string | undefined;
  brand?: string | undefined;
  size?: string | undefined;
  alternativeNumber?: string | undefined;
  onlyWithStock?: boolean | undefined;
  limit?: number | undefined;
  offset?: number | undefined;
}

export interface ManualMergeSearchResponse {
  total_count: number;
  limit: number;
  offset: number;
  items: DuplicateProductItem[];
}

export interface MergeProductOverrides {
  name_ar?: string | undefined;
  part_number?: string | undefined;
  brand?: string | undefined;
  size?: string | undefined;
  alternative_numbers?: string | undefined;
}

export interface MergeDuplicateResult {
  success: boolean;
  master_id: string;
  master_sku: string;
  duplicate_id: string;
  duplicate_sku: string;
  moved_stock_qty: number;
  moved_invoice_items: number;
}

export interface MergeDuplicateBatchResult {
  success: boolean;
  master_id: string;
  master_sku: string;
  master_name: string;
  merged_count: number;
  duplicate_ids: string[];
  duplicate_skus: string[];
  moved_stock_qty: number;
  moved_invoice_items: number;
  alternative_numbers: string | null;
}

export const productMergeApi = {
  findDuplicateGroups: async (
    companyId: string,
    opts: { search?: string | null | undefined; limit?: number | undefined; offset?: number | undefined } = {}
  ): Promise<DuplicateGroupsResponse> => {
    const { data, error } = await supabase.rpc('fn_find_duplicate_products_by_part_brand', {
      p_company_id: companyId,
      ...(opts.search ? { p_search: opts.search } : {}),
      p_limit: opts.limit ?? 20,
      p_offset: opts.offset ?? 0,
    });
    if (error) {
      const parsed = parseError(error);
      throw new Error(parsed.message || 'تعذر تحميل مجموعات الأصناف المكررة');
    }
    return (data ?? { total_groups: 0, limit: 20, offset: 0, groups: [] }) as unknown as DuplicateGroupsResponse;
  },

  searchProductsForManualMerge: async (
    companyId: string,
    params: ManualMergeSearchParams = {}
  ): Promise<ManualMergeSearchResponse> => {
    const { data, error } = await supabase.rpc('fn_search_products_for_manual_merge_v1', {
      p_company_id: companyId,
      ...(params.query?.trim() ? { p_query: params.query.trim() } : {}),
      ...(params.partNumber?.trim() ? { p_part_number: params.partNumber.trim() } : {}),
      ...(params.name?.trim() ? { p_name: params.name.trim() } : {}),
      ...(params.brand?.trim() ? { p_brand: params.brand.trim() } : {}),
      ...(params.size?.trim() ? { p_size: params.size.trim() } : {}),
      ...(params.alternativeNumber?.trim() ? { p_alternative_number: params.alternativeNumber.trim() } : {}),
      p_only_with_stock: Boolean(params.onlyWithStock),
      p_limit: params.limit ?? 50,
      p_offset: params.offset ?? 0,
    });
    if (error) {
      const parsed = parseError(error);
      throw new Error(parsed.message || 'تعذر البحث عن الأصناف للدمج اليدوي');
    }
    return (data ?? { total_count: 0, limit: 50, offset: 0, items: [] }) as unknown as ManualMergeSearchResponse;
  },

  mergeProduct: async (
    companyId: string,
    masterId: string,
    duplicateId: string
  ): Promise<MergeDuplicateResult> => {
    const { data, error } = await supabase.rpc('fn_merge_duplicate_product', {
      p_company_id: companyId,
      p_master_id: masterId,
      p_duplicate_id: duplicateId,
    });
    if (error) {
      const parsed = parseError(error);
      throw new Error(parsed.message || 'تعذر دمج الصنف المكرر');
    }
    return data as unknown as MergeDuplicateResult;
  },

  mergeProductsBatch: async (
    companyId: string,
    masterId: string,
    duplicateIds: string[],
    overrides?: MergeProductOverrides
  ): Promise<MergeDuplicateBatchResult> => {
    const { data, error } = await supabase.rpc('fn_merge_duplicate_product_v2', {
      p_company_id: companyId,
      p_master_id: masterId,
      p_duplicate_ids: duplicateIds,
      p_overrides: (overrides ?? {}) as unknown as import('@/core/database.types').Json,
    });
    if (error) {
      const parsed = parseError(error);
      throw new Error(parsed.message || 'تعذر تنفيذ الدمج الجماعي للأصناف');
    }
    return data as unknown as MergeDuplicateBatchResult;
  },
};
