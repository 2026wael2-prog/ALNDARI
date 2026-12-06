/**
 * [AUDIT-FIX] توزيع خصم فاتورة على البنود بشكل تناسبي وتحويل أسعار الوحدات إلى
 * صافية قبل الإرسال إلى commit_sales_invoice_v2.
 *
 * الخلفية: دالة الاعتماد الخادمية لا تقبل `discount` إطلاقاً وتُهمله، فكان
 * الإجمالي المخزَّن أعلى من «الصافي» الذي تعرضه الواجهة. بتوزيع الخصم على
 * unit_price للبنود (بعد تقريب 4 منازل) يطابق المبلغ المخزَّن إجمالي الواجهة.
 */

import Decimal from 'decimal.js';

export interface NetUnitLine {
  productId: string;
  quantity: number;
  unitPrice: number;
}

export const roundTo4 = (value: number): number =>
  new Decimal(value).toDecimalPlaces(4, Decimal.ROUND_HALF_UP).toNumber();

/**
 * توزيع الخصم الكلي على البنود بنسبة (قيمة البند / الإجمالي) مع سقف للخصم عند
 * قيمة الفاتورة كاملة (لا يمكن أن يصبح إجمالي البند سالباً).
 *
 * @returns نسخة جديدة من البنود بأسعار وحدات صافية (تُترك البنود بلا خصم كما هي)
 */
function reconcileNetRoundingDrift(
  adjusted: NetUnitLine[],
  targetNetTotal: number
): NetUnitLine[] {
  const actualNetTotal = adjusted.reduce(
    (sum, item) =>
      sum +
      new Decimal(item.quantity > 0 ? item.quantity : 0)
        .times(Math.max(0, item.unitPrice))
        .toDecimalPlaces(2, Decimal.ROUND_HALF_UP)
        .toNumber(),
    0
  );
  const residual = new Decimal(targetNetTotal)
    .minus(actualNetTotal)
    .toDecimalPlaces(2, Decimal.ROUND_HALF_UP)
    .toNumber();
  if (Math.abs(residual) < 0.005) return adjusted;

  let bestIdx = -1;
  let bestQty = Infinity;
  adjusted.forEach((item, idx) => {
    const canAbsorb = residual >= 0 || item.unitPrice * item.quantity + residual >= -0.0001;
    if (item.quantity > 0 && canAbsorb && item.quantity < bestQty) {
      bestQty = item.quantity;
      bestIdx = idx;
    }
  });
  if (bestIdx === -1) return adjusted;

  return adjusted.map((line, idx) => {
    if (idx !== bestIdx) return line;
    const newUnit = Math.max(0, line.unitPrice + residual / line.quantity);
    const fitsAt4 =
      Math.abs(
        roundTo4(newUnit) * line.quantity - (line.unitPrice * line.quantity + residual)
      ) < 0.005;
    return {
      ...line,
      unitPrice: fitsAt4
        ? roundTo4(newUnit)
        : new Decimal(newUnit).toDecimalPlaces(6, Decimal.ROUND_HALF_UP).toNumber(),
    };
  });
}

export const netUnitPrices = (
  items: readonly NetUnitLine[],
  invoiceDiscount: number
): NetUnitLine[] => {
  const safeDiscount =
    Number.isFinite(invoiceDiscount) && invoiceDiscount > 0 ? invoiceDiscount : 0;

  if (safeDiscount <= 0) return items.map(item => ({ ...item }));

  const subtotal = items.reduce((sum, item) => {
    const qty = item.quantity > 0 ? item.quantity : 0;
    const unit = item.unitPrice > 0 ? item.unitPrice : 0;
    return sum + qty * unit;
  }, 0);

  if (subtotal <= 0) return items.map(item => ({ ...item }));

  const cappedDiscount = Math.min(safeDiscount, subtotal);
  const targetNetTotal = Math.max(0, subtotal - cappedDiscount);

  const adjusted = items.map(item => {
    const qty = item.quantity > 0 ? item.quantity : 0;
    const unit = item.unitPrice > 0 ? item.unitPrice : 0;
    const lineGross = qty * unit;
    if (qty <= 0 || lineGross <= 0) return { ...item };
    const netLine = lineGross - cappedDiscount * (lineGross / subtotal);
    return { ...item, unitPrice: roundTo4(Math.max(0, netLine) / qty) };
  });

  // [AUDIT FIX 12] Reconcile rounding drift (e.g. 300 × 1 with 0.01 discount)
  return reconcileNetRoundingDrift(adjusted, targetNetTotal);
};
