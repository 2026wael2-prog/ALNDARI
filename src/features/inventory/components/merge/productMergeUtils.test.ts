import { describe, expect, it } from 'vitest';
import {
  aggregateBranchStock,
  buildMergedAlternativeNumbers,
  detectMergeConflicts,
  normalizeOemToken,
  resolveDisplaySize,
  splitAlternativeNumbers,
} from './productMergeUtils';
import type { DuplicateProductItem } from '../../api/productMergeApi';

const makeItem = (overrides: Partial<DuplicateProductItem> = {}): DuplicateProductItem => ({
  id: 'p-1',
  sku: 'SKU-1',
  name_ar: 'فحمات فرامل أمامي',
  part_number: '04465-33450',
  brand: 'TOYOTA',
  size: null,
  alternative_numbers: null,
  sale_price: 100,
  cost_price: 60,
  total_stock: 5,
  invoice_count: 1,
  stock_by_branch: [],
  ...overrides,
});

describe('productMergeUtils', () => {
  it('resolves explicit size before inferring dimensions, STD/oversize, or Arabic size from name', () => {
    expect(resolveDisplaySize(makeItem({ size: '0.50', name_ar: 'بساتم محرك' }))).toEqual({
      value: '0.50',
      inferred: false,
    });
    expect(resolveDisplaySize(makeItem({ name_ar: 'صوفة مكينة 45 * 65 * 8' }))).toEqual({
      value: '45*65*8',
      inferred: true,
    });
    expect(resolveDisplaySize(makeItem({ name_ar: 'سبايك ثابت STD تويوتا' }))).toEqual({
      value: 'STD',
      inferred: true,
    });
    expect(resolveDisplaySize(makeItem({ name_ar: 'جلدة عمود مقاس: 25' }))).toEqual({
      value: '25',
      inferred: true,
    });
    expect(resolveDisplaySize(makeItem({ name_ar: 'فلتر هواء محرك' }))).toEqual({
      value: '—',
      inferred: false,
    });
  });

  it('splits alternative numbers on commas/slashes and deduplicates via normalized OEM excluding master numbers', () => {
    expect(splitAlternativeNumbers('ALT-1 / alt_2, ALT-3، 0; -')).toEqual(['ALT-1', 'alt_2', 'ALT-3']);
    expect(normalizeOemToken('04465-33450 / a')).toBe('0446533450A');

    const master = makeItem({
      id: 'm1',
      sku: 'SKU-M',
      part_number: '04465-33450',
      barcode: 'BRC-M',
      alternative_numbers: 'ALT-100 / ALT-200',
    });
    const dup1 = makeItem({
      id: 'd1',
      sku: 'SKU-D1',
      part_number: '0446533450', // same normalized OEM as master part_number -> excluded
      barcode: 'BRC-D1',
      alternative_numbers: 'alt 100, ALT-300', // alt 100 duplicates ALT-100 -> excluded
    });
    const dup2 = makeItem({
      id: 'd2',
      sku: 'SKU-D2',
      part_number: '04465-33451',
      alternative_numbers: 'ALT-400',
    });

    const merged = buildMergedAlternativeNumbers(master, [dup1, dup2]);
    expect(merged).toBe('ALT-100, ALT-200, ALT-300, SKU-D1, BRC-D1, ALT-400, 04465-33451, SKU-D2');
  });

  it('detects size, brand, and normalized part number conflicts cleanly', () => {
    const cleanGroup = [
      makeItem({ id: '1', part_number: '04465-33450', brand: 'TOYOTA', size: 'STD' }),
      makeItem({ id: '2', part_number: '0446533450', brand: 'toyota', name_ar: 'صنف STD' }),
    ];
    expect(detectMergeConflicts(cleanGroup)).toEqual({
      hasSizeConflict: false,
      distinctSizes: ['STD'],
      hasBrandConflict: false,
      distinctBrands: ['TOYOTA'],
      hasPartNumberConflict: false,
      distinctPartNumbers: ['04465-33450'],
    });

    const conflicted = [
      makeItem({ id: '1', part_number: '04465-33450', brand: 'TOYOTA', size: 'STD' }),
      makeItem({ id: '2', part_number: '04465-33451', brand: 'DENSO', size: '0.25' }),
    ];
    const result = detectMergeConflicts(conflicted);
    expect(result.hasSizeConflict).toBe(true);
    expect(result.distinctSizes).toEqual(['STD', '0.25']);
    expect(result.hasBrandConflict).toBe(true);
    expect(result.distinctBrands).toEqual(['TOYOTA', 'DENSO']);
    expect(result.hasPartNumberConflict).toBe(true);
    expect(result.distinctPartNumbers).toEqual(['04465-33450', '04465-33451']);
  });

  it('aggregates branch + warehouse stock totals sorted descending', () => {
    const items = [
      makeItem({
        id: '1',
        stock_by_branch: [
          { branch_name: 'شحن', warehouse_name: 'المستودع الرئيسي', quantity: 3 },
          { branch_name: 'المكلا', warehouse_name: 'فرع المكلا', quantity: 10 },
        ],
      }),
      makeItem({
        id: '2',
        stock_by_branch: [
          { branch_name: 'شحن', warehouse_name: 'المستودع الرئيسي', quantity: 5 },
          { branch_name: 'عدن', warehouse_name: 'فرع عدن', quantity: 2 },
        ],
      }),
    ];

    expect(aggregateBranchStock(items)).toEqual([
      { branch_name: 'المكلا', warehouse_name: 'فرع المكلا', quantity: 10 },
      { branch_name: 'شحن', warehouse_name: 'المستودع الرئيسي', quantity: 8 },
      { branch_name: 'عدن', warehouse_name: 'فرع عدن', quantity: 2 },
    ]);
  });
});
