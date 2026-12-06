import { describe, expect, it } from 'vitest';
import {
  computeFooterTotalsByCurrency,
  getStatementRowSemanticTone,
} from './statementExcelHelpers';
import type { StatementMovement } from '../../../service';

describe('getStatementRowSemanticTone — تلوين معاملات كشف الحساب (أحمر وأخضر)', () => {
  it('يلوّن فاتورة مبيعات العميل غير المسددة بالأحمر وسند القبض بالأخضر', () => {
    expect(
      getStatementRowSemanticTone(
        { debit: 500, credit: 0, payment_status: 'unpaid', type: 'sale' },
        'customer'
      )
    ).toBe('rose');

    expect(
      getStatementRowSemanticTone(
        { debit: 0, credit: 300, payment_status: undefined, type: 'receipt' },
        'customer'
      )
    ).toBe('emerald');
  });

  it('يلوّن الفاتورة الخالصة بالكامل بالأخضر', () => {
    expect(
      getStatementRowSemanticTone(
        { debit: 250, credit: 0, payment_status: 'paid', type: 'sale' },
        'customer'
      )
    ).toBe('emerald');
  });

  it('يلوّن فاتورة مشتريات المورد غير المسددة بالأحمر وسند الصرف بالأخضر', () => {
    expect(
      getStatementRowSemanticTone(
        { debit: 0, credit: 800, payment_status: 'unpaid', type: 'purchase' },
        'supplier'
      )
    ).toBe('rose');

    expect(
      getStatementRowSemanticTone(
        { debit: 400, credit: 0, payment_status: undefined, type: 'payment' },
        'supplier'
      )
    ).toBe('emerald');
  });
});

describe('computeFooterTotalsByCurrency — دقة الرصيد الختامي والتفقيط', () => {
  it('يثبّت الرصيد الختامي من كامل حركات الفترة حتى عند إخفاء الفواتير المسددة', () => {
    const allMovements: StatementMovement[] = [
      {
        id: 'm1',
        date: '2026-12-01',
        ref: 'INV-1',
        desc: 'فاتورة غير مسددة',
        type: 'sale',
        debit: 6097000,
        credit: 0,
        currency: 'YER',
        balance: 6097000,
        debit_base: 14179,
        credit_base: 0,
      },
      {
        id: 'm2',
        date: '2026-12-31',
        ref: 'JV-ADJ',
        desc: 'تسوية 2026 YER',
        type: 'reconcile_adjust',
        debit: 0,
        credit: 5415000,
        currency: 'YER',
        balance: 682000,
        debit_base: 0,
        credit_base: 12593,
      },
    ];
    // Simulate a filtered view that only shows m1
    const filteredOnly = [allMovements[0]!];
    const totals = computeFooterTotalsByCurrency(filteredOnly, false, undefined, 'customer', allMovements);
    expect(totals).toHaveLength(1);
    expect(totals[0]?.closingBalance).toBe(682000);
  });
});
