import { useQuery, type UseQueryResult } from '@tanstack/react-query';
import { useAuthStore } from '../../auth/store';
import { useBranchFilter } from '../../branches/hooks/useBranchFilter';
import { biAnalyticsService } from '../services/biAnalyticsService';
import type { BiFilterParams } from '../types/biAnalytics';

const hasNonEmptyId = (val?: string | null): val is string =>
  val !== undefined && val !== null && val !== '';

export const useCustomerBiAnalytics = (
  params: BiFilterParams
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getCustomerAnalytics>>> => {
  const { user } = useAuthStore();
  const { branchId: globalBranchId } = useBranchFilter();
  const companyId = user?.company_id;
  const effectiveBranchId = params.branchId !== undefined ? params.branchId : globalBranchId;

  return useQuery({
    queryKey: ['customer_bi_analytics', companyId, effectiveBranchId, params],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getCustomerAnalytics(companyId, {
            ...params,
            branchId: effectiveBranchId,
          })
        : { data: [], totalCount: 0, summary: { totalRevenue: 0, totalProfit: 0, championsCount: 0 } },
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};

export const useSupplierBiAnalytics = (
  params: BiFilterParams
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getSupplierAnalytics>>> => {
  const { user } = useAuthStore();
  const { branchId: globalBranchId } = useBranchFilter();
  const companyId = user?.company_id;
  const effectiveBranchId = params.branchId !== undefined ? params.branchId : globalBranchId;

  return useQuery({
    queryKey: ['supplier_bi_analytics', companyId, effectiveBranchId, params],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getSupplierAnalytics(companyId, {
            ...params,
            branchId: effectiveBranchId,
          })
        : { data: [], totalCount: 0, summary: { totalPurchases: 0, totalDues: 0, avgPaymentRatio: 100 } },
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};

export const useProductBiAnalytics = (
  params: BiFilterParams
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getProductAnalytics>>> => {
  const { user } = useAuthStore();
  const { branchId: globalBranchId } = useBranchFilter();
  const companyId = user?.company_id;
  const effectiveBranchId = params.branchId !== undefined ? params.branchId : globalBranchId;

  return useQuery({
    queryKey: ['product_bi_analytics', companyId, effectiveBranchId, params],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getProductAnalytics(companyId, {
            ...params,
            branchId: effectiveBranchId,
          })
        : { data: [], totalCount: 0, summary: { totalRevenue: 0, totalCogs: 0, totalProfit: 0, stockValuation: 0 } },
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};

export const useEntity360Profile = (
  entityType: 'customer' | 'supplier' | 'product' | null,
  entityId: string | null,
  dateFrom?: string,
  dateTo?: string
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getEntity360Profile>> | null> => {
  const { user } = useAuthStore();
  const { branchId } = useBranchFilter();
  const companyId = user?.company_id;

  return useQuery({
    queryKey: ['entity_360_profile', companyId, branchId, entityType, entityId, dateFrom, dateTo],
    queryFn: async () =>
      hasNonEmptyId(companyId) && entityType !== null && hasNonEmptyId(entityId)
        ? biAnalyticsService.getEntity360Profile(
            companyId,
            entityType,
            entityId,
            dateFrom,
            dateTo,
            branchId
          )
        : null,
    enabled: hasNonEmptyId(companyId) && entityType !== null && hasNonEmptyId(entityId),
    staleTime: 60 * 1000,
  });
};

export const useExecutiveBiSummary = (
  branchId?: string | null,
  dateFrom?: string,
  dateTo?: string
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getExecutiveBiSummary>> | null> => {
  const { user } = useAuthStore();
  const { branchId: globalBranchId } = useBranchFilter();
  const companyId = user?.company_id;
  const effectiveBranchId = branchId !== undefined ? branchId : globalBranchId;

  return useQuery({
    queryKey: ['executive_bi_summary', companyId, effectiveBranchId, dateFrom, dateTo],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getExecutiveBiSummary(companyId, effectiveBranchId, dateFrom, dateTo)
        : null,
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};

export const useSalesBiAnalytics = (
  branchId?: string | null,
  dateFrom?: string,
  dateTo?: string
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getSalesBiAnalytics>> | null> => {
  const { user } = useAuthStore();
  const { branchId: globalBranchId } = useBranchFilter();
  const companyId = user?.company_id;
  const effectiveBranchId = branchId !== undefined ? branchId : globalBranchId;

  return useQuery({
    queryKey: ['sales_bi_analytics', companyId, effectiveBranchId, dateFrom, dateTo],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getSalesBiAnalytics(companyId, effectiveBranchId, dateFrom, dateTo)
        : null,
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};

export const useInventoryBiAnalytics = (
  branchId?: string | null,
  dateFrom?: string,
  dateTo?: string
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getInventoryBiAnalytics>> | null> => {
  const { user } = useAuthStore();
  const { branchId: globalBranchId } = useBranchFilter();
  const companyId = user?.company_id;
  const effectiveBranchId = branchId !== undefined ? branchId : globalBranchId;

  return useQuery({
    queryKey: ['inventory_bi_analytics', companyId, effectiveBranchId, dateFrom, dateTo],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getInventoryBiAnalytics(companyId, effectiveBranchId, dateFrom, dateTo)
        : null,
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};

export const useSupplierPriceComparison = (
  params: BiFilterParams
): UseQueryResult<Awaited<ReturnType<typeof biAnalyticsService.getSupplierPriceComparison>>> => {
  const { user } = useAuthStore();
  const companyId = user?.company_id;

  return useQuery({
    queryKey: ['supplier_price_comparison', companyId, params],
    queryFn: async () =>
      hasNonEmptyId(companyId)
        ? biAnalyticsService.getSupplierPriceComparison(companyId, params)
        : { data: [], totalCount: 0 },
    enabled: hasNonEmptyId(companyId),
    staleTime: 60 * 1000,
  });
};
