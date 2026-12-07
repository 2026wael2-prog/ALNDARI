import { describe, it, expect } from 'vitest';
import { verifyExtractedInvoiceMath } from './invoiceMathVerifier';
import { matchExtractedItemsToCatalog, matchSupplierFromCatalog } from './smartImportMatcher';
import type { ExtractedInvoiceItem } from '../types';

const makeItem = (overrides: Partial<ExtractedInvoiceItem>): ExtractedInvoiceItem => ({
  id: 'i-1',
  name: 'فلتر زيت مكينة هايلكس',
  brand: 'TOYOTA',
  partNumber: '90915-YZZD2',
  quantity: 2,
  unitPrice: 50,
  discount: 0,
  lineTotal: 100,
  confidence: 0.95,
  matchStatus: 'new',
  ...overrides,
});

describe('verifyExtractedInvoiceMath', () => {
  it('marks balanced invoice as valid with zero warnings', () => {
    const items = [
      makeItem({ id: '1', quantity: 2, unitPrice: 50, lineTotal: 100 }),
      makeItem({ id: '2', quantity: 3, unitPrice: 20, lineTotal: 60 }),
    ];
    const { mathCheck, warnings } = verifyExtractedInvoiceMath(items, {
      documentGrandTotal: 160,
    });
    expect(mathCheck.isBalanced).toBe(true);
    expect(mathCheck.linesSum).toBe(160);
    expect(mathCheck.discrepantRowCount).toBe(0);
    expect(warnings).toHaveLength(0);
  });

  it('flags row math discrepancy and grand total mismatch', () => {
    const items = [
      makeItem({ id: '1', quantity: 2, unitPrice: 50, lineTotal: 150 }), // should be 100
    ];
    const { verifiedItems, mathCheck, warnings } = verifyExtractedInvoiceMath(items, {
      documentGrandTotal: 150,
    });
    expect(mathCheck.isBalanced).toBe(false);
    expect(mathCheck.discrepantRowCount).toBe(1);
    expect(verifiedItems[0]?.mathWarning).toContain('فرق حسابي');
    expect(warnings.length).toBeGreaterThanOrEqual(2);
  });
});

describe('smartImportMatcher', () => {
  const catalog = [
    {
      id: 'p-1',
      name_ar: 'فلتر زيت مكينة هايلكس أصلي',
      sku: 'AZ-1001',
      part_number: '90915-YZZD2',
      brand: 'TOYOTA',
      cost_price: 45,
      selling_price: 65,
    },
    {
      id: 'p-2',
      name_ar: 'بواجي شرارة دنسو كامري',
      sku: 'AZ-1002',
      part_number: 'K20HR-U11',
      brand: 'DENSO',
      alternative_numbers: '90919-01235, SK20R11',
      cost_price: 30,
      selling_price: 45,
    },
  ];

  it('matches exact part number + brand as matched, alternative number as matched, fuzzy name as suggested, and unknown as new', () => {
    const extracted: ExtractedInvoiceItem[] = [
      makeItem({ id: '1', partNumber: '90915YZZD2', brand: 'toyota', unitPrice: 48 }),
      makeItem({ id: '2', name: 'بواجي كامري', partNumber: '90919-01235', brand: '', unitPrice: 32 }),
      makeItem({ id: '3', name: 'فلتر زيت مكينة هايلكس', partNumber: '', brand: 'TOYOTA', unitPrice: 40 }),
      makeItem({ id: '4', name: 'دينمو شحن كرسيدا نادر', partNumber: 'ZZ-9999', brand: 'UNKNOWN', unitPrice: 200 }),
    ];

    const matched = matchExtractedItemsToCatalog(extracted, catalog, 25);

    expect(matched[0]?.matchStatus).toBe('matched');
    expect(matched[0]?.matchedProductId).toBe('p-1');

    expect(matched[1]?.matchStatus).toBe('matched');
    expect(matched[1]?.matchedProductId).toBe('p-2');

    expect(matched[2]?.matchStatus).toBe('suggested');
    expect(matched[2]?.matchedProductId).toBe('p-1');

    expect(matched[3]?.matchStatus).toBe('new');
    expect(matched[3]?.suggestedSellingPrice).toBe(250);
  });

  it('matches supplier by phone tail or normalized Arabic name', () => {
    const suppliers = [
      { id: 's-1', name: 'مؤسسة الطيري لقطع الغيار', phone: '771234567' },
      { id: 's-2', name: 'الذبحاني صنعاء', phone: '01401550' },
    ];

    const byPhone = matchSupplierFromCatalog('الطيري', '+967 771234567', suppliers);
    expect(byPhone.best?.id).toBe('s-1');

    const byName = matchSupplierFromCatalog('موسسه الطيري لقطع الغيار', undefined, suppliers);
    expect(byName.best?.id).toBe('s-1');
  });
});
