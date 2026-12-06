import { supabase } from '../../../lib/supabaseClient';
import { fetchAllQueryPages, runOrderedRangeQuery } from '../../../core/utils/dataFetching';
import { toBaseCurrency } from '../../../core/utils/currencyUtils';

/** Analytics and reporting functions */
export const analyticsApi = {
  getInventoryAnalytics: async (
    companyId: string,
    from?: string,
    to?: string,
    branchId?: string | null
  ) => {
    return await fetchAllQueryPages<Record<string, unknown>>(async (rangeFrom, rangeTo) => {
      let query = supabase
        .from('invoice_items')
        .select(
          `
        id,
        quantity,
        unit_price,
        total,
        cost_price,
        product_id,
        products!inner(id, name_ar, sku, purchase_price, cost_price),
        invoices!inner(id, issue_date, type, status, currency_code, exchange_rate, branch_id)
      `
        )
        .eq('invoices.company_id', companyId)
        .is('invoices.deleted_at', null)
        .not('invoices.status', 'in', '("void","cancelled","draft")')
        .in('invoices.type', ['sale', 'sale_return', 'return_sale', 'sales_return']);

      if (branchId) {
        query = query.eq('invoices.branch_id', branchId);
      }

      if (from) {
        query = query.gte('invoices.issue_date', from);
      }
      if (to) {
        query = query.lte('invoices.issue_date', to);
      }

      return await runOrderedRangeQuery<Record<string, unknown>>(
        query.order('id', { ascending: true }),
        rangeFrom,
        rangeTo,
        ''
      );
    });
  },

  getDeadStock: async (companyId: string, daysThreshold: number) => {
    return await supabase.rpc('get_dead_stock', {
      p_company_id: companyId,
      days_threshold: daysThreshold,
    });
  },

  getProductAnalytics: async (productId: string) => {
    const { data, error } = await fetchAllQueryPages<Record<string, unknown>>(
      async (rangeFrom, rangeTo) => {
      const q = supabase
        .from('invoice_items')
        .select(
          `
                id,
                quantity,
                total,
                cost_price,
                invoices!inner(issue_date, type, status, currency_code, exchange_rate)
            `
        )
        .eq('product_id', productId)
        .is('invoices.deleted_at', null)
        .in('invoices.status', ['posted', 'paid', 'confirmed', 'partially_paid'])
        .order('id', { ascending: true });

      return await runOrderedRangeQuery<Record<string, unknown>>(
        q,
        rangeFrom,
        rangeTo,
        ''
      );
    });

    if (error) return { data: null, error };

    const rows = (data || []) as Array<{
      quantity?: number | null;
      total?: number | null;
      cost_price?: number | null;
      invoices?: {
        issue_date?: string | null;
        type?: string | null;
        currency_code?: string | null;
        exchange_rate?: number | null;
      } | null;
    }>;

    let totalQuantitySold = 0;
    let totalPurchasesQty = 0;
    let totalRevenue = 0;
    let totalCogs = 0;
    let saleTxCount = 0;
    let lastSaleDate: string | null = null;

    rows.forEach(row => {
      const invType = row.invoices?.type;
      const qty = Number(row.quantity) || 0;
      const lineTotal = Number(row.total) || 0;
      const lineCost = Number(row.cost_price) || 0;
      const currency = (row.invoices?.currency_code || 'SAR').toUpperCase().trim();
      const rate = Number(row.invoices?.exchange_rate) || 1;
      const toBase = (val: number): number =>
        toBaseCurrency({ amount: val, currency_code: currency, exchange_rate: rate });

      if (invType === 'sale' || invType === 'sale_return' || invType === 'return_sale') {
        const mult = invType === 'sale' ? 1 : -1;
        totalQuantitySold += qty * mult;
        totalRevenue += toBase(lineTotal) * mult;
        // `invoice_items.cost_price` is already recorded in base currency (SAR)
        totalCogs += lineCost * qty * mult;
        saleTxCount += 1;

        if (invType === 'sale' && row.invoices?.issue_date && (!lastSaleDate || row.invoices.issue_date > lastSaleDate)) {
          lastSaleDate = row.invoices.issue_date;
        }
      } else if (invType === 'purchase' || invType === 'purchase_return' || invType === 'return_purchase') {
        const mult = invType === 'purchase' ? 1 : -1;
        totalPurchasesQty += qty * mult;
      }
    });

    return {
      data: {
        total_quantity_sold: totalQuantitySold,
        total_purchases_qty: totalPurchasesQty,
        total_revenue: totalRevenue,
        total_profit: totalRevenue - totalCogs,
        transaction_count: saleTxCount,
        last_sale_date: lastSaleDate,
      },
      error: null,
    };
  },

  getLowStockProducts: async (companyId: string) => {
    return await supabase.rpc('get_low_stock_products', { p_company_id: companyId });
  },
};
