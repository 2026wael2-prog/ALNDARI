import { describe, expect, it } from 'vitest';
import { findBelowCostSaleItem, formatBelowCostError } from './salePriceGuard';

describe('findBelowCostSaleItem', () => {
  it('blocks a SAR sale item priced below cost_price', () => {
    const violation = findBelowCostSaleItem(
      [{ name: 'فحمات فرامل أمامي', quantity: 2, unitPrice: 40, costPrice: 55 }],
      'SAR',
      1
    );
    expect(violation).toEqual({
      name: 'فحمات فرامل أمامي',
      netUnitPriceBase: 40,
      costPrice: 55,
    });
    expect(formatBelowCostError(violation!)).toContain('يُمنع البيع بأقل من سعر الشراء');
  });

  it('blocks a sale item whose net price drops below cost after line discount', () => {
    const violation = findBelowCostSaleItem(
      [{ name: 'فلتر زيت', quantity: 2, unitPrice: 60, discountAmount: 30, costPrice: 50 }],
      'SAR',
      1
    );
    expect(violation).toEqual({
      name: 'فلتر زيت',
      netUnitPriceBase: 45,
      costPrice: 50,
    });
  });

  it('allows sale items priced equal to or above cost_price, or with zero cost_price', () => {
    expect(
      findBelowCostSaleItem(
        [
          { name: 'صنف 1', quantity: 1, unitPrice: 55, costPrice: 55 },
          { name: 'صنف 2', quantity: 3, unitPrice: 80, costPrice: 55 },
          { name: 'صنف 3', quantity: 1, unitPrice: 10, costPrice: 0 },
        ],
        'SAR',
        1
      )
    ).toBeNull();
  });

  it('converts YER unit_price to SAR before comparing with SAR cost_price', () => {
    // 1 SAR = 425 YER -> 17,000 YER = 40 SAR < 50 SAR cost -> BLOCKED
    const blocked = findBelowCostSaleItem(
      [{ name: 'بواجي', quantity: 1, unitPrice: 17000, costPrice: 50 }],
      'YER',
      425
    );
    expect(blocked).not.toBeNull();
    expect(blocked?.netUnitPriceBase).toBe(40);

    // 25,500 YER = 60 SAR >= 50 SAR cost -> ALLOWED
    const allowed = findBelowCostSaleItem(
      [{ name: 'بواجي', quantity: 1, unitPrice: 25500, costPrice: 50 }],
      'YER',
      425
    );
    expect(allowed).toBeNull();
  });
});
