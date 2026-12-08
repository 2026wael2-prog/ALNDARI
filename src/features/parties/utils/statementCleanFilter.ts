import type { StatementMovement } from '../services/statementTypes';
import { isOpeningStatementRow } from './statementOrdering';

const AMOUNT_EPSILON = 0.01;

/**
 * يحدّد ما إذا كانت الحركة تمثّل قيداً عكسياً ناتجاً عن تعديل أو إلغاء مستند
 * (مثل `sales_invoice_edit_reversal` أو `purchase_invoice_edit_reversal`).
 */
export function isReversalStatementMovement(m: StatementMovement): boolean {
  const refType = (m.reference_type ?? '').toLowerCase();
  const rowType = (m.type ?? '').toLowerCase();
  const opType = (m.operation_type ?? '').trim();
  const desc = (m.desc ?? '').trim();

  return (
    refType.endsWith('_reversal') ||
    rowType.endsWith('_reversal') ||
    refType.includes('edit_reversal') ||
    rowType.includes('edit_reversal') ||
    opType.startsWith('قيد عكسي') ||
    desc.startsWith('عكس:') ||
    desc.startsWith('قيد عكسي لتعديل')
  );
}

export interface CleanStatementResult {
  /** الحركات النظيفة بعد إخفاء أزواج القيود المتكافئة (الأصل + العكس) وإعادة احتساب الرصيد التراكمي بدقة */
  cleaned: StatementMovement[];
  /** عدد الحركات المخفية (الأصل + العكس) */
  hiddenCount: number;
  /** عدد أزواج التعديل/العكس المخفية */
  hiddenPairsCount: number;
}

/**
 * يستنتج إشارة التراكم لكل عملة من الحركات الأصلية نفسها:
 * +1 إذا كان الرصيد التراكمي يزداد بـ (debit - credit) (عملاء)،
 * -1 إذا كان يزداد بـ (credit - debit) (موردون).
 */
function detectCurrencySign(
  chronologicalRows: readonly StatementMovement[],
  currency: string,
  fallbackPartyType: 'customer' | 'supplier'
): 1 | -1 {
  let prevBalance: number | null = null;

  for (const row of chronologicalRows) {
    const code = (row.currency || 'SAR').trim().toUpperCase();
    if (code !== currency) continue;

    const bal = Number(row.balance ?? 0);
    if (prevBalance !== null && !isOpeningStatementRow(row)) {
      const net = (Number(row.debit) || 0) - (Number(row.credit) || 0);
      if (Math.abs(net) > AMOUNT_EPSILON) {
        const diff = bal - prevBalance;
        if (Math.abs(diff - net) <= 0.05) return 1;
        if (Math.abs(diff + net) <= 0.05) return -1;
      }
    }
    prevBalance = bal;
  }

  return fallbackPartyType === 'supplier' ? -1 : 1;
}

/**
 * يزيل أزواج قيود التعديل والعكس المتكافئة (`sales_invoice` + `sales_invoice_edit_reversal`،
 * أو `sales_invoice_edit` + `sales_invoice_edit_reversal`، إلخ) التي تشترك في نفس `reference_id`
 * ونفس العملة ومجموع أثرها المالي يساوي صفراً تماماً، ثم يعيد احتساب الرصيد التراكمي
 * لكل عملة بحيث يبقى الرصيد الختامي مطابقاً 100% للرصيد الرسمي من الخادم.
 *
 * ملاحظة محاسبية:
 * - لا يُخفي أبداً مرتجعات المبيعات/المشتريات الحقيقية (`sales_return`, `purchase_return`).
 * - لا يُخفي أي قيد عكسي منفرد ليس له قيد مقابل متطابق في نفس `reference_id` ونفس العملة.
 */
export function cleanStatementReversalPairs(
  chronologicalMovements: readonly StatementMovement[],
  partyType: 'customer' | 'supplier' = 'customer'
): CleanStatementResult {
  if (chronologicalMovements.length === 0) {
    return { cleaned: [], hiddenCount: 0, hiddenPairsCount: 0 };
  }

  const removedIndices = new Set<number>();
  let hiddenPairsCount = 0;

  for (let revIdx = 0; revIdx < chronologicalMovements.length; revIdx++) {
    if (removedIndices.has(revIdx)) continue;
    const rev = chronologicalMovements[revIdx];
    if (!rev || isOpeningStatementRow(rev) || !isReversalStatementMovement(rev)) continue;
    if (!rev.reference_id) continue;

    const revCurrency = (rev.currency || 'SAR').trim().toUpperCase();
    const revDebit = Number(rev.debit) || 0;
    const revCredit = Number(rev.credit) || 0;

    // ابحث عن أول حركة أصلية غير معكوسة بنفس reference_id والعملة وتلغيها تماماً (صافي صفر)
    let matchedOrigIdx = -1;
    for (let origIdx = 0; origIdx < chronologicalMovements.length; origIdx++) {
      if (origIdx === revIdx || removedIndices.has(origIdx)) continue;
      const orig = chronologicalMovements[origIdx];
      if (!orig || isOpeningStatementRow(orig) || isReversalStatementMovement(orig)) continue;
      if (orig.reference_id !== rev.reference_id) continue;

      const origCurrency = (orig.currency || 'SAR').trim().toUpperCase();
      if (origCurrency !== revCurrency) continue;

      const origDebit = Number(orig.debit) || 0;
      const origCredit = Number(orig.credit) || 0;

      if (
        Math.abs(origDebit - revCredit) <= AMOUNT_EPSILON &&
        Math.abs(origCredit - revDebit) <= AMOUNT_EPSILON
      ) {
        matchedOrigIdx = origIdx;
        // فضّل الحركة الأسبق زمنياً (قبل قيد العكس)
        if (origIdx < revIdx) break;
      }
    }

    if (matchedOrigIdx !== -1) {
      removedIndices.add(matchedOrigIdx);
      removedIndices.add(revIdx);
      hiddenPairsCount += 1;
    }
  }

  if (removedIndices.size === 0) {
    return {
      cleaned: [...chronologicalMovements],
      hiddenCount: 0,
      hiddenPairsCount: 0,
    };
  }

  // استنتاج إشارة كل عملة قبل التصفية لضمان تطابق الرصيد التراكمي 100%
  const currencySignMap = new Map<string, 1 | -1>();
  const runningByCurrency = new Map<string, number>();

  const cleaned: StatementMovement[] = [];
  for (let i = 0; i < chronologicalMovements.length; i++) {
    if (removedIndices.has(i)) continue;
    const row = chronologicalMovements[i];
    if (!row) continue;

    const code = (row.currency || 'SAR').trim().toUpperCase();
    let sign = currencySignMap.get(code);
    if (sign === undefined) {
      sign = detectCurrencySign(chronologicalMovements, code, partyType);
      currencySignMap.set(code, sign);
    }

    let nextBalance: number;
    if (isOpeningStatementRow(row)) {
      nextBalance = Math.round((Number(row.balance ?? 0)) * 100) / 100;
    } else {
      const prev = runningByCurrency.get(code) ?? 0;
      const net = ((Number(row.debit) || 0) - (Number(row.credit) || 0)) * sign;
      nextBalance = Math.round((prev + net) * 100) / 100;
    }
    runningByCurrency.set(code, nextBalance);

    cleaned.push({
      ...row,
      balance: nextBalance,
    });
  }

  return {
    cleaned,
    hiddenCount: removedIndices.size,
    hiddenPairsCount,
  };
}
