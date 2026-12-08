import { supabase } from '../../../lib/supabaseClient';
import type { Json } from '../../../core/database.types';
import type {
  ExtractedInvoiceItem,
  ProductMatchCandidate,
  SupplierMatchCandidate,
} from '../types';

export interface CatalogProductLite {
  id: string;
  name_ar?: string | null;
  name?: string | null;
  sku?: string | null;
  part_number?: string | null;
  barcode?: string | null;
  brand?: string | null;
  alternative_numbers?: string | null;
  cost_price?: number | null;
  purchase_price?: number | null;
  selling_price?: number | null;
  sale_price?: number | null;
}

export interface CatalogSupplierLite {
  id: string;
  name: string;
  phone?: string | null;
  type?: string | null;
}

export const normalizeArabicText = (raw: string | null | undefined): string =>
  (raw ?? '')
    .toLowerCase()
    .replace(/[٠-٩]/g, d => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/[۰-۹]/g, d => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)))
    .replace(/[\u064B-\u065F\u0670]/g, '')
    .replace(/[أإآ]/g, 'ا')
    .replace(/ى/g, 'ي')
    .replace(/ة/g, 'ه')
    .replace(/[^\p{L}\p{N}\s]/gu, ' ')
    .replace(/\s+/g, ' ')
    .trim();

export const normalizePartCode = (raw: string | null | undefined): string =>
  (raw ?? '')
    .replace(/[٠-٩]/g, d => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/[^a-zA-Z0-9]/g, '')
    .toUpperCase();

const tokenize = (text: string): string[] =>
  normalizeArabicText(text)
    .split(' ')
    .filter(t => t.length >= 2);

const tokenSimilarity = (a: string, b: string): number => {
  const ta = tokenize(a);
  const tb = tokenize(b);
  if (ta.length === 0 || tb.length === 0) return 0;
  const setB = new Set(tb);
  let overlap = 0;
  for (const token of ta) {
    if (setB.has(token)) {
      overlap += 1;
    } else if (token.length >= 4 && tb.some(bt => bt.includes(token) || token.includes(bt))) {
      overlap += 0.65;
    }
  }
  const union = new Set([...ta, ...tb]).size;
  return union > 0 ? overlap / union : 0;
};

const normalizePhoneTail = (phone: string | null | undefined): string => {
  const digits = (phone ?? '')
    .replace(/[٠-٩]/g, d => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/\D/g, '');
  return digits.length >= 7 ? digits.slice(-8) : digits;
};

/**
 * Matches extracted supplier name/phone against the company's real suppliers directory.
 */
export const matchSupplierFromCatalog = (
  supplierName: string,
  supplierPhone: string | undefined,
  suppliers: CatalogSupplierLite[]
): { best: SupplierMatchCandidate | null; candidates: SupplierMatchCandidate[] } => {
  const normName = normalizeArabicText(supplierName);
  const normPhone = normalizePhoneTail(supplierPhone);
  if (!normName && !normPhone) return { best: null, candidates: [] };

  const scored: SupplierMatchCandidate[] = [];

  for (const sup of suppliers) {
    let score = 0;
    const supPhone = normalizePhoneTail(sup.phone);
    if (normPhone && supPhone && normPhone === supPhone) {
      score = 1.0;
    } else if (normName) {
      const supNameNorm = normalizeArabicText(sup.name);
      if (supNameNorm === normName) {
        score = 0.98;
      } else if (supNameNorm.includes(normName) || normName.includes(supNameNorm)) {
        score = 0.85;
      } else {
        score = tokenSimilarity(normName, supNameNorm);
      }
    }

    if (score >= 0.45) {
      scored.push({
        id: sup.id,
        name: sup.name,
        ...(sup.phone ? { phone: sup.phone } : {}),
        score: Math.round(score * 100) / 100,
      });
    }
  }

  scored.sort((a, b) => b.score - a.score);
  const top = scored.slice(0, 5);
  const best = top[0] && top[0].score >= 0.6 ? top[0] : null;
  return { best, candidates: top };
};

const toCandidate = (
  p: CatalogProductLite,
  score: number,
  reason: ProductMatchCandidate['reason']
): ProductMatchCandidate => ({
  id: p.id,
  name: (p.name_ar || p.name || '').trim(),
  sku: p.sku || '',
  partNumber: p.part_number || '',
  brand: p.brand || '',
  costPrice: Number(p.cost_price ?? p.purchase_price ?? 0) || 0,
  sellingPrice: Number(p.selling_price ?? p.sale_price ?? 0) || 0,
  score: Math.round(score * 100) / 100,
  reason,
});

const applyMatchedCandidate = (
  item: ExtractedInvoiceItem,
  top: ProductMatchCandidate,
  candidates: ProductMatchCandidate[],
  status: 'matched' | 'suggested',
  defaultMarginPercent: number
): ExtractedInvoiceItem => {
  const effectiveUnitPrice = item.unitPrice > 0 ? item.unitPrice : top.costPrice || 0;
  const effectiveLineTotal =
    item.lineTotal > 0
      ? item.lineTotal
      : Math.round(Math.max(0, (item.quantity || 1) * effectiveUnitPrice - (item.discount || 0)) * 100) / 100;
  const suggestedSellingPrice =
    effectiveUnitPrice > 0
      ? Math.round(effectiveUnitPrice * (1 + defaultMarginPercent / 100) * 100) / 100
      : 0;

  if (status === 'matched') {
    return {
      ...item,
      name: top.name || item.name,
      partNumber: top.partNumber || item.partNumber,
      brand: top.brand || item.brand,
      unitPrice: effectiveUnitPrice,
      cost_price: effectiveUnitPrice,
      lineTotal: effectiveLineTotal,
      matchStatus: 'matched',
      matchedProductId: top.id,
      matchedProductName: top.name,
      matchedSku: top.sku,
      catalogCostPrice: top.costPrice,
      suggestedSellingPrice: top.sellingPrice || suggestedSellingPrice,
      candidates: candidates.slice(0, 3),
    };
  }

  return {
    ...item,
    partNumber: item.partNumber || top.partNumber,
    brand: item.brand || top.brand,
    unitPrice: effectiveUnitPrice,
    cost_price: effectiveUnitPrice,
    lineTotal: effectiveLineTotal,
    matchStatus: 'suggested',
    matchedProductId: top.id,
    matchedProductName: top.name,
    matchedSku: top.sku,
    catalogCostPrice: top.costPrice,
    suggestedSellingPrice: top.sellingPrice || suggestedSellingPrice,
    candidates: candidates.slice(0, 3),
  };
};

/**
 * 3-Tier Catalog Matcher:
 * - Tier 1 (Exact): part_number + brand / part_number / sku / alternative_numbers -> 'matched'
 * - Tier 2 (Fuzzy): normalized Arabic name + brand similarity >= 0.58 -> 'suggested'
 * - Tier 3 (New): no strong match -> 'new' (auto-created on confirmation with suggested selling price)
 */
export const matchExtractedItemsToCatalog = (
  items: ExtractedInvoiceItem[],
  catalog: CatalogProductLite[],
  defaultMarginPercent = 25
): ExtractedInvoiceItem[] => {
  // Pre-index catalog for O(1) exact code lookups
  const byPartCode = new Map<string, CatalogProductLite[]>();
  const bySku = new Map<string, CatalogProductLite>();
  const byAltCode = new Map<string, CatalogProductLite[]>();

  for (const prod of catalog) {
    const pCode = normalizePartCode(prod.part_number);
    if (pCode.length >= 3) {
      const list = byPartCode.get(pCode) ?? [];
      list.push(prod);
      byPartCode.set(pCode, list);
    }
    const skuCode = normalizePartCode(prod.sku);
    if (skuCode.length >= 3) {
      bySku.set(skuCode, prod);
    }
    const barcode = normalizePartCode(prod.barcode);
    if (barcode.length >= 3) {
      bySku.set(barcode, prod);
    }
    if (prod.alternative_numbers) {
      const altTokens = prod.alternative_numbers
        .split(/[,،;\s/|]+/)
        .map(normalizePartCode)
        .filter(c => c.length >= 3);
      for (const alt of altTokens) {
        const list = byAltCode.get(alt) ?? [];
        list.push(prod);
        byAltCode.set(alt, list);
      }
    }
  }

  return items.map(item => {
    const itemCode = normalizePartCode(item.partNumber);
    const itemBrandNorm = normalizeArabicText(item.brand);
    const candidates: ProductMatchCandidate[] = [];
    const seenIds = new Set<string>();

    const addCandidate = (cand: ProductMatchCandidate) => {
      if (seenIds.has(cand.id)) return;
      seenIds.add(cand.id);
      candidates.push(cand);
    };

    // Tier 1: Exact part_number / SKU / alternative_numbers
    if (itemCode.length >= 3) {
      const partHits = byPartCode.get(itemCode) ?? [];
      for (const hit of partHits) {
        const hitBrand = normalizeArabicText(hit.brand);
        const sameBrand = Boolean(itemBrandNorm && hitBrand && hitBrand === itemBrandNorm);
        addCandidate(toCandidate(hit, sameBrand ? 1.0 : 0.95, sameBrand ? 'exact_part_brand' : 'exact_part'));
      }

      const skuHit = bySku.get(itemCode);
      if (skuHit) {
        addCandidate(toCandidate(skuHit, 0.95, 'exact_sku'));
      }

      const altHits = byAltCode.get(itemCode) ?? [];
      for (const hit of altHits) {
        addCandidate(toCandidate(hit, 0.92, 'exact_alt'));
      }
    }

    // Tier 2: Fuzzy Arabic name + brand match (only if no 1.0 exact match yet)
    if (candidates.length === 0 && item.name.trim().length >= 3) {
      const fuzzyHits: ProductMatchCandidate[] = [];
      for (const prod of catalog) {
        const prodName = prod.name_ar || prod.name || '';
        if (!prodName) continue;
        let sim = tokenSimilarity(item.name, prodName);
        if (sim < 0.45) continue;

        const prodBrand = normalizeArabicText(prod.brand);
        if (itemBrandNorm && prodBrand && itemBrandNorm === prodBrand) {
          sim = Math.min(0.9, sim + 0.12);
        } else {
          sim = Math.min(0.88, sim);
        }
        if (sim >= 0.55) {
          fuzzyHits.push(toCandidate(prod, sim, 'fuzzy_name'));
        }
      }
      fuzzyHits.sort((a, b) => b.score - a.score);
      for (const fh of fuzzyHits.slice(0, 3)) {
        addCandidate(fh);
      }
    }

    candidates.sort((a, b) => b.score - a.score);
    const top = candidates[0];
    const suggestedSellingPrice =
      item.unitPrice > 0
        ? Math.round(item.unitPrice * (1 + defaultMarginPercent / 100) * 100) / 100
        : 0;

    if (top && top.score >= 0.92) {
      return applyMatchedCandidate(item, top, candidates, 'matched', defaultMarginPercent);
    }

    if (top && top.score >= 0.55) {
      return applyMatchedCandidate(item, top, candidates, 'suggested', defaultMarginPercent);
    }

    return {
      ...item,
      matchStatus: 'new',
      suggestedSellingPrice,
      candidates: [],
    };
  });
};

interface ServerMatchEntry {
  itemIndex: number;
  candidates: ProductMatchCandidate[];
}

/**
 * Full-catalog server-side matcher (searches ALL 43k+ active products via pg_trgm +
 * product_search_numbers in a single RPC). Falls back to local client matching if
 * companyId is absent or the RPC is unreachable.
 */
export const matchExtractedItemsOnServer = async (
  companyId: string | undefined,
  items: ExtractedInvoiceItem[],
  fallbackCatalog: CatalogProductLite[],
  defaultMarginPercent = 25
): Promise<ExtractedInvoiceItem[]> => {
  if (!companyId || items.length === 0) {
    return matchExtractedItemsToCatalog(items, fallbackCatalog, defaultMarginPercent);
  }

  try {
    const payload = items.map(it => ({
      name: it.name || '',
      partNumber: it.partNumber || '',
      brand: it.brand || '',
    }));

    const { data, error } = await supabase.rpc('match_smart_import_products', {
      p_company_id: companyId,
      p_items: payload as unknown as Json,
    });

    if (error || !Array.isArray(data)) {
      return matchExtractedItemsToCatalog(items, fallbackCatalog, defaultMarginPercent);
    }

    const byIndex = new Map<number, ProductMatchCandidate[]>();
    for (const row of data as unknown as ServerMatchEntry[]) {
      if (typeof row?.itemIndex === 'number' && Array.isArray(row.candidates)) {
        byIndex.set(row.itemIndex, row.candidates);
      }
    }

    return items.map((item, idx) => {
      const candidates = byIndex.get(idx) ?? [];
      const top = candidates[0];
      const suggestedSellingPrice =
        item.unitPrice > 0
          ? Math.round(item.unitPrice * (1 + defaultMarginPercent / 100) * 100) / 100
          : 0;

      if (top && top.score >= 0.7) {
        return applyMatchedCandidate(item, top, candidates, 'matched', defaultMarginPercent);
      }

      if (top && top.score >= 0.32) {
        return applyMatchedCandidate(item, top, candidates, 'suggested', defaultMarginPercent);
      }

      return {
        ...item,
        matchStatus: 'new',
        suggestedSellingPrice,
        candidates: [],
      };
    });
  } catch {
    return matchExtractedItemsToCatalog(items, fallbackCatalog, defaultMarginPercent);
  }
};
