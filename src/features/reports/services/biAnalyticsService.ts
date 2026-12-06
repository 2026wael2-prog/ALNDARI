import { supabase } from '../../../lib/supabaseClient';
import { logger } from '../../../core/utils/logger';
import { optArg } from '@/core/utils/rpcArgs';
import type {
  BiFilterParams,
  CustomerBiRecord,
  SupplierBiRecord,
  ProductBiRecord,
  Entity360Profile,
  ExecutiveBiSummary,
  SalesBiAnalyticsData,
  InventoryBiData,
  SupplierPriceComparisonRecord,
} from '../types/biAnalytics';

export const biAnalyticsService = {
  /**
   * جلب تحليلات وترتيب العملاء من قاعدة البيانات مباشرة (Backend RPC)
   */
  getCustomerAnalytics: async (
    companyId: string,
    params: BiFilterParams
  ): Promise<{
    data: CustomerBiRecord[];
    totalCount: number;
    summary: {
      totalRevenue: number;
      totalProfit: number;
      championsCount: number;
    };
  }> => {
    const { data, error } = await supabase.rpc('get_customer_bi_analytics', {
      p_company_id: companyId,
      ...optArg('p_branch_id', params.branchId),
      ...optArg('p_date_from', params.dateFrom),
      ...optArg('p_date_to', params.dateTo),
      p_metric: params.metric || 'revenue',
      p_loyalty_segment: params.segment || 'all',
      p_page: params.page || 1,
      p_page_size: params.pageSize || 25,
      ...optArg('p_search', params.search),
    });

    if (error) {
      logger.error('BI', `Failed to fetch customer BI analytics: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    const records = (data as unknown as CustomerBiRecord[]) || [];
    const first = records[0];
    return {
      data: records,
      totalCount: first ? first.total_records || 0 : 0,
      summary: {
        totalRevenue: first ? first.summary_total_revenue || 0 : 0,
        totalProfit: first ? first.summary_total_profit || 0 : 0,
        championsCount: first ? first.summary_champions_count || 0 : 0,
      },
    };
  },

  /**
   * جلب تحليلات وترتيب الموردين من قاعدة البيانات مباشرة (Backend RPC)
   */
  getSupplierAnalytics: async (
    companyId: string,
    params: BiFilterParams
  ): Promise<{
    data: SupplierBiRecord[];
    totalCount: number;
    summary: {
      totalPurchases: number;
      totalDues: number;
      avgPaymentRatio: number;
    };
  }> => {
    const { data, error } = await supabase.rpc('get_supplier_bi_analytics', {
      p_company_id: companyId,
      ...optArg('p_branch_id', params.branchId),
      ...optArg('p_date_from', params.dateFrom),
      ...optArg('p_date_to', params.dateTo),
      p_metric: params.metric || 'spend',
      p_page: params.page || 1,
      p_page_size: params.pageSize || 25,
      ...optArg('p_search', params.search),
    });

    if (error) {
      logger.error('BI', `Failed to fetch supplier BI analytics: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    const records = (data as unknown as SupplierBiRecord[]) || [];
    const first = records[0];
    return {
      data: records,
      totalCount: first ? first.total_records || 0 : 0,
      summary: {
        totalPurchases: first ? first.summary_total_purchases || 0 : 0,
        totalDues: first ? first.summary_total_dues || 0 : 0,
        avgPaymentRatio: first ? first.summary_avg_payment_ratio || 100 : 100,
      },
    };
  },

  /**
   * جلب تحليلات وحركة وربحية الأصناف من قاعدة البيانات مباشرة (Backend RPC)
   */
  getProductAnalytics: async (
    companyId: string,
    params: BiFilterParams
  ): Promise<{
    data: ProductBiRecord[];
    totalCount: number;
    summary: {
      totalRevenue: number;
      totalCogs: number;
      totalProfit: number;
      stockValuation: number;
    };
  }> => {
    const { data, error } = await supabase.rpc('get_product_bi_analytics_v2', {
      p_company_id: companyId,
      ...optArg('p_branch_id', params.branchId),
      ...optArg('p_category_id', params.categoryId),
      ...optArg('p_date_from', params.dateFrom),
      ...optArg('p_date_to', params.dateTo),
      p_view_type: params.viewType || 'profitability',
      p_page: params.page || 1,
      p_page_size: params.pageSize || 25,
      ...optArg('p_search', params.search),
      ...optArg('p_brand', params.brand),
    });

    if (error) {
      logger.error('BI', `Failed to fetch product BI analytics: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    const records = (data as unknown as ProductBiRecord[]) || [];
    const first = records[0];
    return {
      data: records,
      totalCount: first ? first.total_records || 0 : 0,
      summary: {
        totalRevenue: first ? first.summary_total_revenue || 0 : 0,
        totalCogs: first ? first.summary_total_cogs || 0 : 0,
        totalProfit: first ? first.summary_total_profit || 0 : 0,
        stockValuation: first ? first.summary_stock_valuation || 0 : 0,
      },
    };
  },

  /**
   * جلب الملف التحليلي الشامل 360° لعميل أو مورد أو منتج
   */
  // eslint-disable-next-line max-params
  getEntity360Profile: async (
    companyId: string,
    entityType: 'customer' | 'supplier' | 'product',
    entityId: string,
    dateFrom?: string,
    dateTo?: string,
    branchId?: string | null
  ): Promise<Entity360Profile | null> => {
    const { data, error } = await supabase.rpc('get_entity_360_profile', {
      p_company_id: companyId,
      p_entity_type: entityType,
      p_entity_id: entityId,
      ...optArg('p_date_from', dateFrom),
      ...optArg('p_date_to', dateTo),
      ...optArg('p_branch_id', branchId),
    });

    if (error) {
      logger.error('BI', `Failed to fetch 360 profile (${entityType}:${entityId}): ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    return (data as unknown as Entity360Profile) || null;
  },

  /**
   * جلب ملخص لوحة القيادة التنفيذية العليا ومقارنة الفترات
   */
  getExecutiveBiSummary: async (
    companyId: string,
    branchId?: string | null,
    dateFrom?: string,
    dateTo?: string
  ): Promise<ExecutiveBiSummary | null> => {
    const { data, error } = await supabase.rpc('get_executive_bi_summary', {
      p_company_id: companyId,
      ...optArg('p_branch_id', branchId),
      ...optArg('p_date_from', dateFrom),
      ...optArg('p_date_to', dateTo),
      p_compare_period: true,
    });

    if (error) {
      logger.error('BI', `Failed to fetch executive BI summary: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    return (data as unknown as ExecutiveBiSummary) || null;
  },

  /**
   * جلب تحليلات المبيعات حسب الفروع وطرق الدفع والاتجاه اليومي
   */
  getSalesBiAnalytics: async (
    companyId: string,
    branchId?: string | null,
    dateFrom?: string,
    dateTo?: string
  ): Promise<SalesBiAnalyticsData | null> => {
    const { data, error } = await supabase.rpc('get_sales_bi_analytics', {
      p_company_id: companyId,
      ...optArg('p_branch_id', branchId),
      ...optArg('p_date_from', dateFrom),
      ...optArg('p_date_to', dateTo),
    });

    if (error) {
      logger.error('BI', `Failed to fetch sales BI analytics: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    return (data as unknown as SalesBiAnalyticsData) || null;
  },

  /**
   * جلب تحليلات المخزون المتقدمة حسب الفروع والتصنيفات والماركات والتحويلات والجرد
   */
  getInventoryBiAnalytics: async (
    companyId: string,
    branchId?: string | null,
    dateFrom?: string,
    dateTo?: string
  ): Promise<InventoryBiData | null> => {
    const { data, error } = await supabase.rpc('get_inventory_bi_analytics', {
      p_company_id: companyId,
      ...optArg('p_branch_id', branchId),
      ...optArg('p_date_from', dateFrom),
      ...optArg('p_date_to', dateTo),
    });

    if (error) {
      logger.error('BI', `Failed to fetch inventory BI analytics: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    return (data as unknown as InventoryBiData) || null;
  },

  /**
   * مقارنة أسعار الشراء التاريخية للمنتجات بين الموردين
   */
  getSupplierPriceComparison: async (
    companyId: string,
    params: BiFilterParams
  ): Promise<{ data: SupplierPriceComparisonRecord[]; totalCount: number }> => {
    const { data, error } = await supabase.rpc('get_supplier_price_comparison_v2', {
      p_company_id: companyId,
      ...optArg('p_date_from', params.dateFrom),
      ...optArg('p_date_to', params.dateTo),
      p_page: params.page || 1,
      p_page_size: params.pageSize || 25,
      ...optArg('p_search', params.search),
    });

    if (error) {
      logger.error('BI', `Failed to fetch supplier price comparison: ${error.message ?? 'unknown'}`, error);
      throw error;
    }

    const records = (data as unknown as SupplierPriceComparisonRecord[]) || [];
    const first = records[0];
    return {
      data: records,
      totalCount: first ? first.total_records || 0 : 0,
    };
  },
};
