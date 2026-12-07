import type { ExtractedInvoiceItem, InvoiceMathVerification } from '../types';

const round2 = (n: number): number => Math.round(n * 100) / 100;

export interface MathVerifyOptions {
  documentGrandTotal?: number | null;
  invoiceDiscount?: number;
  invoiceTax?: number;
}

/**
 * Verifies every line item's math (`qty * unitPrice - discount == lineTotal`)
 * and cross-checks the sum against the printed grand total on the invoice.
 */
export const verifyExtractedInvoiceMath = (
  items: ExtractedInvoiceItem[],
  options: MathVerifyOptions = {}
): {
  verifiedItems: ExtractedInvoiceItem[];
  mathCheck: InvoiceMathVerification;
  warnings: string[];
} => {
  const warnings: string[] = [];
  let discrepantRowCount = 0;
  let linesSum = 0;
  let confidenceSum = 0;

  const verifiedItems = items.map(item => {
    const qty = Math.max(0, Number(item.quantity) || 0);
    const price = Math.max(0, Number(item.unitPrice) || 0);
    const discount = Math.max(0, Number(item.discount) || 0);
    const computedTotal = round2(Math.max(0, qty * price - discount));
    const reportedTotal =
      Number(item.lineTotal) > 0 ? round2(Number(item.lineTotal)) : computedTotal;
    const diff = round2(Math.abs(computedTotal - reportedTotal));

    // Allow tiny rounding tolerance (0.05 or 0.1% of line total)
    const tolerance = Math.max(0.05, computedTotal * 0.001);
    const hasMismatch = reportedTotal > 0 && diff > tolerance;

    if (hasMismatch) {
      discrepantRowCount += 1;
    }

    linesSum += computedTotal;
    confidenceSum += Number(item.confidence) || 0.9;

    const base: ExtractedInvoiceItem = {
      ...item,
      quantity: qty,
      stock_quantity: qty,
      unitPrice: price,
      cost_price: price,
      discount,
      lineTotal: computedTotal,
    };

    if (hasMismatch) {
      base.mathDiscrepancy = diff;
      base.mathWarning = `فرق حسابي: المحسوب ${computedTotal.toFixed(2)} مقابل المستخرج ${reportedTotal.toFixed(2)}`;
    } else {
      delete base.mathDiscrepancy;
      delete base.mathWarning;
    }
    return base;
  });

  linesSum = round2(linesSum);
  const invoiceDiscount = Math.max(0, Number(options.invoiceDiscount) || 0);
  const invoiceTax = Math.max(0, Number(options.invoiceTax) || 0);
  const expectedGrandTotal = round2(Math.max(0, linesSum - invoiceDiscount + invoiceTax));
  const documentGrandTotal =
    options.documentGrandTotal !== undefined &&
    options.documentGrandTotal !== null &&
    Number(options.documentGrandTotal) > 0
      ? round2(Number(options.documentGrandTotal))
      : null;

  const difference =
    documentGrandTotal !== null ? round2(expectedGrandTotal - documentGrandTotal) : 0;
  const grandTolerance =
    documentGrandTotal !== null ? Math.max(0.5, documentGrandTotal * 0.002) : 0.5;
  const isBalanced =
    discrepantRowCount === 0 &&
    (documentGrandTotal === null || Math.abs(difference) <= grandTolerance);

  const averageConfidence =
    verifiedItems.length > 0 ? round2(confidenceSum / verifiedItems.length) : 0;

  if (discrepantRowCount > 0) {
    warnings.push(
      `يوجد ${discrepantRowCount} سطر به فرق حسابي بين (الكمية × السعر) وإجمالي السطر — يرجى المراجعة.`
    );
  }
  if (documentGrandTotal !== null && Math.abs(difference) > grandTolerance) {
    warnings.push(
      `إجمالي الأصناف (${expectedGrandTotal.toFixed(2)}) يختلف عن إجمالي الفاتورة الورقية (${documentGrandTotal.toFixed(2)}) بفارق ${Math.abs(difference).toFixed(2)}.`
    );
  }
  if (averageConfidence > 0 && averageConfidence < 0.78) {
    warnings.push(
      'مستوى وضوح بعض الأسطر منخفض — يُنصح بإعادة الفحص بوضع «الدقة القصوى (Gemini 2.5 Pro)».'
    );
  }

  return {
    verifiedItems,
    mathCheck: {
      linesSum,
      expectedGrandTotal,
      documentGrandTotal,
      difference,
      isBalanced,
      discrepantRowCount,
      averageConfidence,
    },
    warnings,
  };
};
