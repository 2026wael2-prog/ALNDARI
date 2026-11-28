import type { DuplicateBranchStock, DuplicateProductItem } from '../../api/productMergeApi';

/** Normalizes part numbers / SKU / alternative tokens identically to SQL normalize_oem_v1. */
export function normalizeOemToken(raw: string | null | undefined): string {
  if (!raw) return '';
  return raw.replace(/[\s\-/.]+/g, '').toUpperCase();
}

/** Splits an alternative numbers string using comma, slash, Arabic comma, semicolon, or newline. */
export function splitAlternativeNumbers(raw: string | null | undefined): string[] {
  if (!raw) return [];
  return raw
    .split(/[,/،;\r\n]+/)
    .map(t => t.trim())
    .filter(t => t !== '' && t !== '-' && t !== '--' && t !== '---' && t !== '0' && t !== '.');
}

/** Resolves explicit or inferred product size from product name (e.g. STD, 0.25, 45*65*8). */
export function resolveDisplaySize(
  item: Pick<DuplicateProductItem, 'size' | 'name_ar'>
): { value: string; inferred: boolean } {
  const explicit = (item.size ?? '').trim();
  if (explicit && explicit !== '-' && explicit !== '0') {
    return { value: explicit, inferred: false };
  }
  const name = item.name_ar || '';
  const dimMatch = name.match(
    /\b\d{1,3}(?:\.\d+)?\s*[*xX×]\s*\d{1,3}(?:\.\d+)?(?:\s*[*xX×]\s*\d{1,3}(?:\.\d+)?)?\b/
  );
  if (dimMatch) {
    return { value: dimMatch[0].replace(/\s+/g, ''), inferred: true };
  }
  const stdMatch = name.match(/\b(STD|0\.25|0\.50|0\.75|1\.00|025|050|075|100)\b/i);
  if (stdMatch) {
    return { value: stdMatch[1].toUpperCase(), inferred: true };
  }
  const arSizeMatch = name.match(/(?:مقاس|قياس)\s*[:\-]?\s*([^\s،,()]+)/);
  if (arSizeMatch?.[1]) {
    return { value: arSizeMatch[1], inferred: true };
  }
  return { value: '—', inferred: false };
}

/** Builds a clean, deduplicated comma-separated list of alternative numbers for the merged master. */
export function buildMergedAlternativeNumbers(
  master: Pick<DuplicateProductItem, 'part_number' | 'sku' | 'barcode' | 'alternative_numbers'>,
  duplicates: Array<
    Pick<DuplicateProductItem, 'part_number' | 'sku' | 'barcode' | 'alternative_numbers'>
  >
): string {
  const masterNormPn = normalizeOemToken(master.part_number);
  const masterNormSku = normalizeOemToken(master.sku);
  const seen = new Set<string>();
  const ordered: string[] = [];

  const pushToken = (tok: string | null | undefined) => {
    const clean = (tok ?? '').trim();
    if (!clean || clean === '-' || clean === '--' || clean === '---' || clean === '0' || clean === '.') {
      return;
    }
    const norm = normalizeOemToken(clean);
    if (!norm) return;
    if ((masterNormPn && norm === masterNormPn) || (masterNormSku && norm === masterNormSku)) {
      return;
    }
    if (!seen.has(norm)) {
      seen.add(norm);
      ordered.push(clean);
    }
  };

  for (const tok of splitAlternativeNumbers(master.alternative_numbers)) {
    pushToken(tok);
  }

  for (const dup of duplicates) {
    for (const tok of splitAlternativeNumbers(dup.alternative_numbers)) {
      pushToken(tok);
    }
    pushToken(dup.part_number);
    pushToken(dup.sku);
    pushToken(dup.barcode);
  }

  return ordered.join(', ');
}

export interface MergeConflictsSummary {
  hasSizeConflict: boolean;
  distinctSizes: string[];
  hasBrandConflict: boolean;
  distinctBrands: string[];
  hasPartNumberConflict: boolean;
  distinctPartNumbers: string[];
}

/** Detects size, brand, or normalized part_number differences across candidate items before merging. */
export function detectMergeConflicts(items: DuplicateProductItem[]): MergeConflictsSummary {
  const sizesMap = new Map<string, string>();
  const brandsMap = new Map<string, string>();
  const pnsMap = new Map<string, string>();

  for (const item of items) {
    const sz = resolveDisplaySize(item);
    if (sz.value !== '—') {
      const key = sz.value.toUpperCase();
      if (!sizesMap.has(key)) sizesMap.set(key, sz.value);
    }

    const brand = (item.brand ?? '').trim();
    if (brand && brand !== '-' && brand !== '--' && brand !== '0') {
      const key = brand.replace(/\s+/g, ' ').toUpperCase();
      if (!brandsMap.has(key)) brandsMap.set(key, brand);
    }

    const pn = (item.part_number ?? '').trim();
    const normPn = normalizeOemToken(pn);
    if (normPn) {
      if (!pnsMap.has(normPn)) pnsMap.set(normPn, pn);
    }
  }

  const distinctSizes = Array.from(sizesMap.values());
  const distinctBrands = Array.from(brandsMap.values());
  const distinctPartNumbers = Array.from(pnsMap.values());

  return {
    hasSizeConflict: distinctSizes.length > 1,
    distinctSizes,
    hasBrandConflict: distinctBrands.length > 1,
    distinctBrands,
    hasPartNumberConflict: distinctPartNumbers.length > 1,
    distinctPartNumbers,
  };
}

/** Sums warehouse stock per branch + warehouse across multiple products to preview post-merge stock. */
export function aggregateBranchStock(items: DuplicateProductItem[]): DuplicateBranchStock[] {
  const byKey = new Map<string, DuplicateBranchStock>();

  for (const item of items) {
    for (const sb of item.stock_by_branch ?? []) {
      const key = `${sb.branch_name}::${sb.warehouse_name}`;
      const existing = byKey.get(key);
      if (existing) {
        existing.quantity += Number(sb.quantity) || 0;
      } else {
        byKey.set(key, {
          branch_name: sb.branch_name,
          warehouse_name: sb.warehouse_name,
          quantity: Number(sb.quantity) || 0,
        });
      }
    }
  }

  return Array.from(byKey.values()).sort((a, b) => b.quantity - a.quantity);
}
