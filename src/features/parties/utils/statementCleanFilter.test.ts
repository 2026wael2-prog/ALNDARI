import { describe, expect, it } from 'vitest';
import type { StatementMovement } from '../services/statementTypes';
import { cleanStatementReversalPairs } from './statementCleanFilter';

const makeRow = (overrides: Partial<StatementMovement>): StatementMovement => ({
  id: 'row-1',
  date: '2026-12-07',
  ref: 'INV-1',
  desc: 'فاتورة مبيعات',
  type: 'sales_invoice',
  debit: 0,
  credit: 0,
  currency: 'SAR',
  balance: 0,
  reference_id: 'inv-1',
  reference_type: 'sales_invoice',
  is_bf: 0,
  ...overrides,
});

describe('cleanStatementReversalPairs', () => {
  it('collapses edit + reversal pair for an edited invoice (Mahdi Abdullah case) and preserves exact closing balance', () => {
    const rows: StatementMovement[] = [
      makeRow({
        id: 'BF-SAR',
        date: '2026-12-01',
        ref: 'رصيد سابق',
        type: 'brought_forward',
        reference_type: 'brought_forward',
        reference_id: null,
        debit: 256,
        credit: 0,
        balance: 256,
        is_bf: 1,
      }),
      makeRow({
        id: 'sale-1',
        ref: 'INV-B1-20261207-0002',
        reference_id: 'inv-0002',
        debit: 820,
        balance: 1076,
      }),
      makeRow({
        id: 'ret-1',
        ref: 'RET-B1-20261207-0002',
        type: 'sales_return',
        reference_type: 'sales_return',
        reference_id: 'ret-0002',
        credit: 820,
        balance: 256,
      }),
      makeRow({
        id: 'sale-7-orig',
        ref: 'INV-B1-20261207-0007',
        reference_id: 'inv-0007',
        debit: 740,
        balance: 996,
      }),
      makeRow({
        id: 'sale-7-edit',
        ref: 'INV-B1-20261207-0007',
        type: 'sales_invoice_edit',
        reference_type: 'sales_invoice_edit',
        reference_id: 'inv-0007',
        debit: 840,
        balance: 1836,
      }),
      makeRow({
        id: 'sale-7-rev',
        date: '2026-12-08',
        ref: 'INV-B1-20261207-0007',
        type: 'sales_invoice_edit_reversal',
        reference_type: 'sales_invoice_edit_reversal',
        reference_id: 'inv-0007',
        credit: 740,
        balance: 1096,
      }),
    ];

    const result = cleanStatementReversalPairs(rows, 'customer');

    expect(result.hiddenPairsCount).toBe(1);
    expect(result.hiddenCount).toBe(2);
    expect(result.cleaned.map(r => r.id)).toEqual(['BF-SAR', 'sale-1', 'ret-1', 'sale-7-edit']);
    expect(result.cleaned.map(r => r.balance)).toEqual([256, 1076, 256, 1096]);
  });

  it('collapses repeated identical-amount edits (Hisham case: +100, -100, +100 -> single +100)', () => {
    const rows: StatementMovement[] = [
      makeRow({
        id: 'edit-1',
        ref: 'INV-B1-20261207-0005',
        type: 'sales_invoice_edit',
        reference_type: 'sales_invoice_edit',
        reference_id: 'inv-0005',
        debit: 100,
        balance: 100,
      }),
      makeRow({
        id: 'rev-1',
        ref: 'INV-B1-20261207-0005',
        type: 'sales_invoice_edit_reversal',
        reference_type: 'sales_invoice_edit_reversal',
        reference_id: 'inv-0005',
        credit: 100,
        balance: 0,
      }),
      makeRow({
        id: 'edit-2',
        ref: 'INV-B1-20261207-0005',
        type: 'sales_invoice_edit',
        reference_type: 'sales_invoice_edit',
        reference_id: 'inv-0005',
        debit: 100,
        balance: 100,
      }),
    ];

    const result = cleanStatementReversalPairs(rows, 'customer');
    expect(result.hiddenPairsCount).toBe(1);
    expect(result.cleaned.map(r => r.id)).toEqual(['edit-2']);
    expect(result.cleaned[0]?.balance).toBe(100);
  });

  it('never hides real sales returns even if the amount matches a sale', () => {
    const rows: StatementMovement[] = [
      makeRow({ id: 's1', reference_id: 'inv-1', debit: 500, balance: 500 }),
      makeRow({
        id: 'r1',
        type: 'sales_return',
        reference_type: 'sales_return',
        reference_id: 'ret-1',
        credit: 500,
        balance: 0,
      }),
    ];

    const result = cleanStatementReversalPairs(rows, 'customer');
    expect(result.hiddenPairsCount).toBe(0);
    expect(result.cleaned).toHaveLength(2);
  });
});
