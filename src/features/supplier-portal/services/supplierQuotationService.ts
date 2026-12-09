import { supabase } from '../../../lib/supabaseClient';
import { logger } from '../../../core/utils/logger';
import { parseError } from '../../../core/utils/errorUtils';
import type {
  ComparisonVendorScore,
  ItemAvailability,
  QuotationItemDraft,
  QuotationRevision,
  QuotationStatus,
  VendorQuotation,
} from '../types';

const inflightMutations = new Set<string>();

interface RawQuotationItemRow {
  quotation_item_id: string;
  rfq_item_id?: string | null;
  product_id?: string | null;
  offered_quantity: number | string;
  unit_of_measure?: string | null;
  unit_price: number | string;
  discount_percentage?: number | string | null;
  tax_percentage?: number | string | null;
  total_price: number | string;
  vendor_sku?: string | null;
  availability?: string | null;
  lead_time_days?: number | string | null;
  warranty_days?: number | string | null;
  vendor_notes?: string | null;
  product?: {
    name_ar?: string | null;
    description?: string | null;
    part_number?: string | null;
  } | null;
}

interface RawQuotationRow {
  quotation_id: string;
  company_id: string;
  quotation_number?: string | null;
  rfq_id?: string | null;
  supplier_id: string;
  status: string;
  current_revision_number?: number | null;
  valid_until?: string | null;
  currency?: string | null;
  exchange_rate?: number | string | null;
  subtotal?: number | string | null;
  discount_amount?: number | string | null;
  tax_amount?: number | string | null;
  total_amount?: number | string | null;
  delivery_lead_time_days?: number | string | null;
  warranty_terms?: string | null;
  terms_and_conditions?: string | null;
  notes?: string | null;
  converted_po_id?: string | null;
  created_at: string;
  updated_at?: string | null;
  prc_suppliers?: {
    supplier_id: string;
    legal_name: string;
    trade_name?: string | null;
  } | null;
  rfq?: {
    rfq_number: string;
  } | null;
  prc_quotation_items?: RawQuotationItemRow[] | null;
}

export async function getVendorQuotations(
  companyId: string,
  supplierId?: string
): Promise<VendorQuotation[]> {
  try {
    let query = supabase
      .from('prc_quotations')
      .select(
        `
        quotation_id,
        company_id,
        quotation_number,
        rfq_id,
        supplier_id,
        status,
        current_revision_number,
        valid_until,
        currency,
        exchange_rate,
        subtotal,
        discount_amount,
        tax_amount,
        total_amount,
        delivery_lead_time_days,
        warranty_terms,
        terms_and_conditions,
        notes,
        converted_po_id,
        created_at,
        updated_at,
        prc_suppliers (
          supplier_id,
          legal_name,
          trade_name
        ),
        rfq:rfq_id (
          rfq_number
        ),
        prc_quotation_items (
          quotation_item_id,
          rfq_item_id,
          product_id,
          offered_quantity,
          unit_of_measure,
          unit_price,
          discount_percentage,
          tax_percentage,
          total_price,
          vendor_sku,
          availability,
          lead_time_days,
          warranty_days,
          vendor_notes,
          product:product_id (
            name_ar,
            description,
            part_number
          )
        )
      `
      )
      .eq('company_id', companyId)
      .order('created_at', { ascending: false });

    if (supplierId) {
      query = query.eq('supplier_id', supplierId);
    }

    const { data, error } = await query;
    if (error) throw error;

    const rawQuotes = (data || []) as unknown as RawQuotationRow[];
    return rawQuotes.map((row): VendorQuotation => ({
      quotation_id: row.quotation_id,
      company_id: row.company_id,
      quotation_number: row.quotation_number || 'VQ-DRAFT',
      rfq_id: row.rfq_id || null,
      rfq_number: row.rfq?.rfq_number || null,
      supplier_id: row.supplier_id,
      supplier_name:
        row.prc_suppliers?.trade_name || row.prc_suppliers?.legal_name || 'مورد معتمد',
      status: row.status as QuotationStatus,
      current_revision_number: row.current_revision_number || 1,
      valid_until: row.valid_until || null,
      currency: row.currency || 'SAR',
      exchange_rate: Number(row.exchange_rate) || 1,
      subtotal: Number(row.subtotal) || 0,
      discount_amount: Number(row.discount_amount) || 0,
      tax_amount: Number(row.tax_amount) || 0,
      total_amount: Number(row.total_amount) || 0,
      delivery_lead_time_days: Number(row.delivery_lead_time_days) || 0,
      warranty_terms: row.warranty_terms || null,
      terms_and_conditions: row.terms_and_conditions || null,
      notes: row.notes || null,
      converted_po_id: row.converted_po_id || null,
      created_at: row.created_at,
      updated_at: row.updated_at || row.created_at,
      items: (row.prc_quotation_items || []).map((item): QuotationItemDraft => ({
        id: item.quotation_item_id,
        ...(item.rfq_item_id ? { rfq_item_id: item.rfq_item_id } : {}),
        product_id: item.product_id || '',
        product_name: item.product?.name_ar || item.product?.description || 'صنف',
        oem_number: item.product?.part_number ?? null,
        vendor_sku: item.vendor_sku ?? null,
        quantity: Number(item.offered_quantity) || 1,
        unit_of_measure: item.unit_of_measure || 'حبة',
        unit_price: Number(item.unit_price) || 0,
        discount_percentage: Number(item.discount_percentage) || 0,
        discount_amount: 0,
        tax_percentage: Number(item.tax_percentage) || 0,
        tax_amount: 0,
        net_unit_price: Number(item.unit_price) || 0,
        total_price: Number(item.total_price) || 0,
        availability: (item.availability as ItemAvailability) || 'in_stock',
        lead_time_days: Number(item.lead_time_days) || 0,
        warranty_days: Number(item.warranty_days) || 0,
        vendor_notes: item.vendor_notes || '',
      })),
    }));
  } catch (err) {
    logger.error('supplierPortalService.getVendorQuotations', 'Failed to load quotations', err);
    throw parseError(err);
  }
}

export async function submitQuotationRevision(payload: {
  companyId: string;
  quotationId: string;
  items: QuotationItemDraft[];
  subtotal: number;
  discount: number;
  tax: number;
  total: number;
  currency: string;
  leadTimeDays?: number;
  warrantyDays?: number;
  validityDate?: string | null;
  terms?: string | null;
  notes?: string | null;
}): Promise<{ success: boolean; revision_number: number; total_amount: number }> {
  const mutationKey = `revision:${payload.quotationId}`;
  if (inflightMutations.has(mutationKey)) {
    throw new Error('جارٍ إرسال المراجعة بالفعل، يرجى الانتظار');
  }
  inflightMutations.add(mutationKey);
  try {
    const { data, error } = await supabase.rpc('submit_vendor_quotation_revision', {
      p_company_id: payload.companyId,
      p_quotation_id: payload.quotationId,
      p_items: JSON.stringify(payload.items),
      p_subtotal: payload.subtotal,
      p_discount: payload.discount,
      p_tax: payload.tax,
      p_total: payload.total,
      p_currency: payload.currency,
      p_lead_time_days: payload.leadTimeDays || 0,
      p_warranty_days: payload.warrantyDays || 0,
      ...(payload.validityDate ? { p_validity_date: payload.validityDate } : {}),
      ...(payload.terms ? { p_terms: payload.terms } : {}),
      ...(payload.notes ? { p_notes: payload.notes } : {}),
    });

    if (error) throw new Error(error.message);
    return data as unknown as { success: boolean; revision_number: number; total_amount: number };
  } catch (err) {
    logger.error('supplierPortalService.submitQuotationRevision', 'RPC failed', err);
    throw parseError(err);
  } finally {
    inflightMutations.delete(mutationKey);
  }
}

export async function convertQuotationToPO(payload: {
  companyId: string;
  quotationId: string;
  expectedDeliveryDate?: string | null;
  notes?: string | null;
}): Promise<{ success: boolean; po_id: string; po_number: string; quotation_id: string }> {
  const mutationKey = `po:${payload.quotationId}`;
  if (inflightMutations.has(mutationKey)) {
    throw new Error('جارٍ تحويل عرض السعر بالفعل، يرجى الانتظار');
  }
  inflightMutations.add(mutationKey);
  try {
    const { data, error } = await supabase.rpc(
      'convert_quotation_to_po_transactional' as never,
      {
        p_company_id: payload.companyId,
        p_quotation_id: payload.quotationId,
        p_expected_delivery_date: payload.expectedDeliveryDate || null,
        p_notes: payload.notes || null,
      } as never
    );

    if (error) throw new Error(error.message);
    return data;
  } catch (err) {
    logger.error('supplierPortalService.convertQuotationToPO', 'PO conversion failed', err);
    throw parseError(err);
  } finally {
    inflightMutations.delete(mutationKey);
  }
}

export function calculateComparisonMatrix(
  quotations: VendorQuotation[]
): ComparisonVendorScore[] {
  if (quotations.length === 0) return [];

  const minPrice = Math.min(...quotations.map(q => q.total_amount).filter(p => p > 0)) || 1;
  const minDelivery =
    Math.min(...quotations.map(q => q.delivery_lead_time_days).filter(d => d > 0)) || 1;
  const maxWarranty =
    Math.max(
      ...quotations.map(q => q.items.reduce((max, i) => Math.max(max, i.warranty_days), 0))
    ) || 1;

  const scored: ComparisonVendorScore[] = quotations.map(quote => {
    const priceScore =
      quote.total_amount > 0 ? Math.round((minPrice / quote.total_amount) * 100) : 0;
    const leadDays = quote.delivery_lead_time_days > 0 ? quote.delivery_lead_time_days : 7;
    const deliveryScore = Math.round((minDelivery / leadDays) * 100);
    const inStockCount = quote.items.filter(i => i.availability === 'in_stock').length;
    const availabilityRate =
      quote.items.length > 0 ? Math.round((inStockCount / quote.items.length) * 100) : 100;
    const quoteWarranty = quote.items.reduce((max, i) => Math.max(max, i.warranty_days), 0);
    const warrantyScore = maxWarranty > 0 ? Math.round((quoteWarranty / maxWarranty) * 100) : 50;
    const totalScore = Math.round(
      priceScore * 0.4 + deliveryScore * 0.25 + availabilityRate * 0.2 + warrantyScore * 0.15
    );

    return {
      quotation_id: quote.quotation_id,
      supplier_id: quote.supplier_id,
      supplier_name: quote.supplier_name || 'مورد',
      quotation_number: quote.quotation_number,
      total_amount: quote.total_amount,
      currency: quote.currency,
      delivery_lead_time_days: quote.delivery_lead_time_days,
      availability_rate: availabilityRate,
      warranty_days: quoteWarranty,
      price_score: priceScore,
      delivery_score: deliveryScore,
      availability_score: availabilityRate,
      warranty_score: warrantyScore,
      overall_score: totalScore,
      rank: 1,
      is_recommended: false,
      badges: {
        is_lowest_price: quote.total_amount === minPrice && minPrice > 0,
        is_fastest_delivery: leadDays === minDelivery,
        is_best_availability: availabilityRate === 100,
        is_best_warranty: quoteWarranty === maxWarranty && maxWarranty > 0,
      },
      items: quote.items,
    };
  });

  scored.sort((a, b) => b.overall_score - a.overall_score);
  scored.forEach((s, idx) => {
    s.rank = idx + 1;
    s.is_recommended = idx === 0;
  });

  return scored;
}

export async function getQuotationRevisions(quotationId: string): Promise<QuotationRevision[]> {
  try {
    const { data, error } = await supabase
      .from('prc_quotation_revisions')
      .select('*')
      .eq('quotation_id', quotationId)
      .order('revision_number', { ascending: false });

    if (error) throw error;

    return (data || []).map((r): QuotationRevision => ({
      id: r.id,
      quotation_id: r.quotation_id,
      revision_number: r.revision_number,
      status: r.status,
      subtotal: r.subtotal,
      discount_amount: r.discount_amount,
      tax_amount: r.tax_amount,
      total_amount: r.total_amount,
      currency: r.currency || 'SAR',
      delivery_lead_time_days: Number(r.delivery_lead_time_days) || 0,
      warranty_days: Number(r.warranty_days) || 0,
      notes: r.notes ?? null,
      terms_and_conditions: r.terms_and_conditions ?? null,
      items_snapshot: Array.isArray(r.items_snapshot)
        ? (r.items_snapshot as unknown as QuotationItemDraft[])
        : [],
      created_at: r.created_at,
    }));
  } catch (err) {
    logger.error(
      'supplierPortalService.getQuotationRevisions',
      'Failed to load quotation revisions',
      err
    );
    throw parseError(err);
  }
}
