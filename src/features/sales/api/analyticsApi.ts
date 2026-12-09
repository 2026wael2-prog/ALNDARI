import { supabase } from '@/lib/supabaseClient';
import { logger } from '@/core/utils/logger';
import {
  batchLookupParties,
  batchLookupProducts,
  computePreviousDateRange,
  fetchAllQueryPages,
  runOrderedRangeQuery,
} from '@/core/utils/dataFetching';

interface SalesAnalyticsInvoiceRow {
  id: string;
  type?: string | null;
  total_amount?: number | string | null;
  total_document_amount?: number | string | null;
  exchange_rate?: number | string | null;
  currency_code?: string | null;
  payment_method?: string | null;
  issue_date?: string | null;
  party_id?: string | null;
}

export const analyticsApi = {
  getSalesAnalytics: async (params: {
    company_id: string;
    start_date?: string;
    end_date?: string;
    branch_id?: string | null;
    currency?: 'ALL' | 'SAR' | 'YER';
    payment_type?: 'ALL' | 'cash' | 'credit' | 'bank' | 'network';
  }) => {
    const mainPeriodPromise = fetchAllQueryPages<SalesAnalyticsInvoiceRow>(async (from, to) => {
      let query = supabase
        .from('invoices')
        .select(
          'id, type, total_amount, total_document_amount, issue_date, payment_method, currency_code, exchange_rate, party_id'
        )
        .eq('company_id', params.company_id)
        .in('type', ['sale', 'sale_return'])
        .neq('status', 'void')
        .neq('status', 'cancelled')
        .is('deleted_at', null);

      if (params.branch_id) {
        query = query.eq('branch_id', params.branch_id);
      }
      if (params.currency && params.currency !== 'ALL') {
        query = query.eq('currency_code', params.currency);
      }
      if (params.payment_type && params.payment_type !== 'ALL') {
        query = query.eq('payment_method', params.payment_type);
      }
      if (params.start_date) {
        query = query.gte('issue_date', params.start_date);
      }
      if (params.end_date) {
        query = query.lte('issue_date', params.end_date);
      }

      return await runOrderedRangeQuery<SalesAnalyticsInvoiceRow>(
        query.order('id', { ascending: true }),
        from,
        to,
        ''
      );
    });

    // 2. Build previous period comparison query if dates are provided
    let prevQueryPromise: Promise<{ data: SalesAnalyticsInvoiceRow[] | null; error: unknown }> =
      Promise.resolve({
        data: null,
        error: null,
      });

    if (params.start_date && params.end_date) {
      const { startDate: prevStart, endDate: prevEnd } = computePreviousDateRange(
        params.start_date,
        params.end_date
      );

      prevQueryPromise = fetchAllQueryPages<SalesAnalyticsInvoiceRow>(async (from, to) => {
        let prevQ = supabase
          .from('invoices')
          .select('id, type, total_amount, total_document_amount, currency_code, exchange_rate')
          .eq('company_id', params.company_id)
          .in('type', ['sale', 'sale_return'])
          .neq('status', 'void')
          .neq('status', 'cancelled')
          .is('deleted_at', null)
          .gte('issue_date', prevStart)
          .lte('issue_date', prevEnd);

        if (params.branch_id) prevQ = prevQ.eq('branch_id', params.branch_id);
        if (params.currency && params.currency !== 'ALL') {
          prevQ = prevQ.eq('currency_code', params.currency);
        }
        if (params.payment_type && params.payment_type !== 'ALL') {
          prevQ = prevQ.eq('payment_method', params.payment_type);
        }

        return await runOrderedRangeQuery<SalesAnalyticsInvoiceRow>(
          prevQ.order('id', { ascending: true }),
          from,
          to,
          ''
        );
      });
    }

    // Run main query and previous period query concurrently in parallel
    const [{ data: rawInvRows, error: invErr }, { data: prevRows }] = await Promise.all([
      mainPeriodPromise,
      prevQueryPromise,
    ]);

    if (invErr) {
      logger.error('Sales', 'Error fetching sales analytics', invErr);
      return { data: null, error: invErr as { message?: string } };
    }

    const invRows = (rawInvRows ?? []) as unknown as Array<{
      id: string;
      type?: string | null;
      total_amount?: number | string | null;
      total_document_amount?: number | string | null;
      exchange_rate?: number | string | null;
      currency_code?: string | null;
      payment_method?: string | null;
      issue_date?: string | null;
      party_id?: string | null;
    }>;

    let totalSales = 0;
    let totalReturns = 0;
    let totalSalesSAR = 0;
    let totalSalesYER = 0;
    let cashSalesSAR = 0;
    let cashSalesYER = 0;
    let creditSalesSAR = 0;
    let creditSalesYER = 0;
    let totalReturnsSAR = 0;
    let totalReturnsYER = 0;
    let invoiceCount = 0;

    const byDay = new Map<string, { sales: number; returns: number }>();
    const byMethod = new Map<string, number>();
    const byCust = new Map<
      string,
      { customerName: string; totalAmount: number; invoiceCount: number }
    >();

    for (const r of invRows) {
      const amt = Number(r.total_amount) || 0;
      const docAmt = Number(r.total_document_amount) || 0;
      const curr = (r.currency_code || 'SAR').toUpperCase();
      const method = r.payment_method || 'cash';

      let baseAmt = amt;
      if (params.currency && params.currency !== 'ALL') {
        // When filtered specifically by a single currency (e.g. YER or SAR),
        // use nominal currency amounts directly to preserve accurate values
        baseAmt = curr !== 'SAR' && docAmt > 0 ? docAmt : amt;
      } else {
        // [FIX] In our database, total_amount is ALREADY converted to base SAR by the backend triggers.
        // Re-converting total_amount through toBaseCurrency was dividing SAR by 410 again, distorting sales by ~43%!
        baseAmt = amt;
      }
      const day = r.issue_date || '';
      const dEntry = byDay.get(day) ?? { sales: 0, returns: 0 };

      if (r.type === 'sale') {
        totalSales += baseAmt;
        invoiceCount += 1;
        dEntry.sales += baseAmt;
        byMethod.set(method, (byMethod.get(method) ?? 0) + baseAmt);

        if (curr === 'SAR') {
          totalSalesSAR += amt;
          if (method === 'cash') cashSalesSAR += amt;
          else if (method === 'credit') creditSalesSAR += amt;
        } else if (curr === 'YER') {
          const yerNominal = docAmt > 0 ? docAmt : amt;
          totalSalesYER += yerNominal;
          if (method === 'cash') cashSalesYER += yerNominal;
          else if (method === 'credit') creditSalesYER += yerNominal;
        }

        const partyId = r.party_id;
        if (partyId) {
          const cEntry = byCust.get(partyId) ?? {
            customerName: 'عميل',
            totalAmount: 0,
            invoiceCount: 0,
          };
          cEntry.totalAmount += baseAmt;
          cEntry.invoiceCount += 1;
          byCust.set(partyId, cEntry);
        }
      } else if (r.type === 'sale_return') {
        totalReturns += baseAmt;
        dEntry.returns += baseAmt;
        if (curr === 'SAR') totalReturnsSAR += amt;
        else if (curr === 'YER') totalReturnsYER += docAmt > 0 ? docAmt : amt;
      }

      if (day) byDay.set(day, dEntry);
    }

    // 3. Fast decoupled batch customer names lookup for top 10 customers only (< 15ms)
    const topCustomerEntries = Array.from(byCust.entries())
      .sort((a, b) => b[1].totalAmount - a[1].totalAmount)
      .slice(0, 10);

    const partyMap = await batchLookupParties(
      topCustomerEntries.map(([id]) => id),
      supabase
    );

    for (const entry of topCustomerEntries) {
      const found = partyMap.get(entry[0]);
      if (found) entry[1].customerName = found.name;
    }

    // 3.5 Fast decoupled top products lookup across all matching sale invoices (batched)
    const saleInvoices = (invRows || []).filter(r => r.type === 'sale');
    const invoiceScaleById = new Map<string, number>();
    for (const r of saleInvoices) {
      const curr = (r.currency_code || 'SAR').toUpperCase();
      const amt = Number(r.total_amount) || 0;
      const docAmt = Number(r.total_document_amount) || 0;
      const useNominal = Boolean(params.currency && params.currency !== 'ALL');
      if (useNominal) {
        invoiceScaleById.set(r.id, 1);
      } else if (curr !== 'SAR' && docAmt > 0 && amt > 0) {
        invoiceScaleById.set(r.id, amt / docAmt);
      } else {
        invoiceScaleById.set(r.id, 1);
      }
    }
    const saleInvoiceIds = saleInvoices.map(r => r.id);

    let topProducts: Array<{
      productId: string;
      productName: string;
      sku?: string;
      partNumber?: string | null;
      brand?: string | null;
      quantity: number;
      revenue: number;
    }> = [];

    if (saleInvoiceIds.length > 0) {
      const CHUNK = 100;
      const itemBatches: Array<
        Array<{ invoice_id: string; product_id: string | null; quantity: number | null; total: number | null }>
      > = [];
      for (let i = 0; i < saleInvoiceIds.length; i += CHUNK) {
        const chunk = saleInvoiceIds.slice(i, i + CHUNK);
        const { data: itemRows, error: itemsError } = await fetchAllQueryPages<{
          invoice_id: string;
          product_id: string | null;
          quantity: number | null;
          total: number | null;
        }>((from, to) =>
          runOrderedRangeQuery(
            supabase
              .from('invoice_items')
              .select('invoice_id, product_id, quantity, total')
              .in('invoice_id', chunk),
            from,
            to,
            'id'
          )
        );
        if (itemsError) {
          logger.error('analyticsApi', 'Failed to fetch invoice_items chunk for sales analytics', {
            error: itemsError,
          });
        }
        if (itemRows.length > 0) itemBatches.push(itemRows);
      }
      const allItemRows = itemBatches.flat();

      if (allItemRows.length > 0) {
        const prodMap = new Map<string, { quantity: number; revenue: number }>();
        for (const it of allItemRows) {
          const pid = it.product_id;
          if (pid) {
            const scale = invoiceScaleById.get(it.invoice_id) ?? 1;
            const entry = prodMap.get(pid) ?? { quantity: 0, revenue: 0 };
            entry.quantity += it.quantity ?? 0;
            entry.revenue += (it.total ?? 0) * scale;
            prodMap.set(pid, entry);
          }
        }

        const topProdEntries = Array.from(prodMap.entries())
          .sort((a, b) => b[1].revenue - a[1].revenue)
          .slice(0, 10);

        const prodDetailsMap = await batchLookupProducts(
          topProdEntries.map(([id]) => id),
          supabase
        );

        topProducts = topProdEntries.map(([pid, v]) => {
          const detail = prodDetailsMap.get(pid);
          return {
            productId: pid,
            productName: detail?.name_ar || 'صنف',
            ...(detail?.sku ? { sku: detail.sku } : {}),
            partNumber: detail?.part_number ?? null,
            brand: detail?.brand ?? null,
            quantity: v.quantity,
            revenue: v.revenue,
          };
        });
      }
    }

    // 4. Calculate previous period metrics (matching current period currency rules — no double conversion)
    let prevTotalSales = 0;
    let prevTotalReturns = 0;
    for (const pr of prevRows || []) {
      const amt = Number(pr.total_amount) || 0;
      const docAmt = Number(pr.total_document_amount) || 0;
      const curr = (pr.currency_code || 'SAR').toUpperCase();
      let baseAmt = amt;
      if (params.currency && params.currency !== 'ALL') {
        baseAmt = curr !== 'SAR' && docAmt > 0 ? docAmt : amt;
      } else {
        // invoices.total_amount is ALREADY in base SAR — do not re-convert via toBaseCurrency
        baseAmt = amt;
      }
      if (pr.type === 'sale') prevTotalSales += baseAmt;
      else if (pr.type === 'sale_return') prevTotalReturns += baseAmt;
    }
    const prevNetSales = prevTotalSales - prevTotalReturns;

    const netSales = totalSales - totalReturns;
    return {
      data: {
        totalSales,
        totalReturns,
        netSales,
        totalSalesSAR,
        totalSalesYER,
        cashSalesSAR,
        cashSalesYER,
        creditSalesSAR,
        creditSalesYER,
        totalReturnsSAR,
        totalReturnsYER,
        invoiceCount,
        averageInvoiceValue: invoiceCount > 0 ? totalSales / invoiceCount : 0,
        prevTotalSales,
        prevTotalReturns,
        prevNetSales,
        topProducts,
        topCustomers: topCustomerEntries.map(([customerId, v]) => ({ customerId, ...v })),
        salesByDay: Array.from(byDay.entries())
          .map(([date, v]) => ({ date, ...v }))
          .sort((a, b) => a.date.localeCompare(b.date)),
        salesByPaymentMethod: Array.from(byMethod.entries()).map(([method, amount]) => ({
          method,
          amount,
        })),
      },
      error: null,
    };
  },
};
