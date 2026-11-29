import { describe, it, expect } from 'vitest';
import {
  calculatePartyStats,
  classifyPartyBalance,
  filterPartiesStrict,
  getPartyActiveCurrencies,
  getPartyCurrencyBalance,
  hasMultipleActiveCurrencies,
  sortParties,
} from './partyStatementService';
import type { Party } from '../types';

const makeParty = (overrides: Partial<Party>): Party =>
  ({
    id: 'p-1',
    company_id: 'c-1',
    name: 'عميل اختبار',
    type: 'customer',
    status: 'active',
    balance: 0,
    balances_by_currency: [],
    ...overrides,
  }) as Party;

describe('classifyPartyBalance & calculatePartyStats', () => {
  it('classifies single-currency debtor, creditor, and settled (including dust <= 0.01)', () => {
    expect(
      classifyPartyBalance({ balance: 150, balances_by_currency: [{ currency: 'SAR', balance: 150 }] })
    ).toBe('debtor');
    expect(
      classifyPartyBalance({ balance: -855, balances_by_currency: [{ currency: 'SAR', balance: -855 }] })
    ).toBe('creditor');
    expect(
      classifyPartyBalance({ balance: 0.004, balances_by_currency: [{ currency: 'SAR', balance: 0.004 }] })
    ).toBe('settled');
  });

  it('detects opposite-sign multi-currency customers and computes strict per-currency receivables/payables', () => {
    const mixed = makeParty({
      id: 'p-mixed',
      balance: 200,
      balances_by_currency: [
        { currency: 'SAR', balance: 500 },
        { currency: 'YER', balance: -127500 },
      ],
    });
    expect(classifyPartyBalance(mixed)).toBe('mixed_currency');
    expect(hasMultipleActiveCurrencies(mixed)).toBe(true);
    expect(getPartyCurrencyBalance(mixed, 'SAR')).toBe(500);
    expect(getPartyCurrencyBalance(mixed, 'YER')).toBe(-127500);
    expect(getPartyActiveCurrencies(mixed)).toEqual([
      { currency: 'SAR', balance: 500 },
      { currency: 'YER', balance: -127500 },
    ]);

    const sarDebtor = makeParty({
      id: 'p-debtor',
      balance: 1000,
      balances_by_currency: [{ currency: 'SAR', balance: 1000 }],
    });
    const sarCreditor = makeParty({
      id: 'p-creditor',
      balance: -300,
      balances_by_currency: [{ currency: 'SAR', balance: -300 }],
    });
    const yerDebtor = makeParty({
      id: 'p-yer-debtor',
      balance: 100,
      balances_by_currency: [{ currency: 'YER', balance: 42500 }],
    });
    const settled = makeParty({
      id: 'p-settled',
      balance: 0.005,
      balances_by_currency: [{ currency: 'YER', balance: 0.005 }],
    });

    const all = [mixed, sarDebtor, sarCreditor, yerDebtor, settled];
    const stats = calculatePartyStats(all);

    expect(stats.debtorCount).toBe(2);
    expect(stats.creditorCount).toBe(1);
    expect(stats.mixedCurrencyCount).toBe(1);
    expect(stats.settledCount).toBe(1);

    const sarStat = stats.byCurrency?.find(c => c.currency === 'SAR');
    const yerStat = stats.byCurrency?.find(c => c.currency === 'YER');

    expect(sarStat).toEqual({
      currency: 'SAR',
      balance: 1200,
      receivable: 1500,
      payable: 300,
      count: 3,
      debtorCount: 2,
      creditorCount: 1,
    });
    expect(yerStat).toEqual({
      currency: 'YER',
      balance: -85000,
      receivable: 42500,
      payable: 127500,
      count: 2,
      debtorCount: 1,
      creditorCount: 1,
    });

    // Strict per-currency filtering: YER creditors must include `mixed` even though its converted SAR net is +200!
    const yerCreditors = filterPartiesStrict({
      parties: all,
      currencyFilter: 'YER',
      statusFilter: 'creditors',
    });
    expect(yerCreditors.map(p => p.id)).toEqual(['p-mixed']);

    const sarDebtors = filterPartiesStrict({
      parties: all,
      currencyFilter: 'SAR',
      statusFilter: 'debtors',
    });
    expect(sarDebtors.map(p => p.id)).toEqual(['p-mixed', 'p-debtor']);

    const mixedOnly = filterPartiesStrict({
      parties: all,
      currencyFilter: 'MIXED',
      statusFilter: 'all',
    });
    expect(mixedOnly.map(p => p.id)).toEqual(['p-mixed']);
  });

  it('filters strictly by roleFilter (all | only | both) for customer and supplier lists', () => {
    const cust = makeParty({ id: 'c-1', type: 'customer', balance: 100 });
    const supp = makeParty({ id: 's-1', type: 'supplier', balance: -200 });
    const dual = makeParty({ id: 'b-1', type: 'both', balance: 50 });

    const customerScope = [cust, dual];
    expect(
      filterPartiesStrict({
        parties: customerScope,
        currencyFilter: 'ALL',
        statusFilter: 'all',
        roleFilter: 'all',
        partyType: 'customer',
      }).map(p => p.id)
    ).toEqual(['c-1', 'b-1']);

    expect(
      filterPartiesStrict({
        parties: customerScope,
        currencyFilter: 'ALL',
        statusFilter: 'all',
        roleFilter: 'only',
        partyType: 'customer',
      }).map(p => p.id)
    ).toEqual(['c-1']);

    expect(
      filterPartiesStrict({
        parties: customerScope,
        currencyFilter: 'ALL',
        statusFilter: 'all',
        roleFilter: 'both',
        partyType: 'customer',
      }).map(p => p.id)
    ).toEqual(['b-1']);

    const supplierScope = [supp, dual];
    expect(
      filterPartiesStrict({
        parties: supplierScope,
        currencyFilter: 'ALL',
        statusFilter: 'all',
        roleFilter: 'only',
        partyType: 'supplier',
      }).map(p => p.id)
    ).toEqual(['s-1']);

    expect(
      filterPartiesStrict({
        parties: supplierScope,
        currencyFilter: 'ALL',
        statusFilter: 'all',
        roleFilter: 'both',
        partyType: 'supplier',
      }).map(p => p.id)
    ).toEqual(['b-1']);
  });

  it('sorts parties by name, debt, credit, and activity respecting active currency', () => {
    const p1 = makeParty({
      id: 'p-1',
      name: 'بدر',
      balance: 200,
      last_invoice_date: '2026-11-10',
      balances_by_currency: [
        { currency: 'SAR', balance: 200 },
        { currency: 'YER', balance: 50000 },
      ],
    });
    const p2 = makeParty({
      id: 'p-2',
      name: 'أحمد',
      balance: -500,
      last_invoice_date: '2026-11-28',
      balances_by_currency: [
        { currency: 'SAR', balance: -500 },
        { currency: 'YER', balance: 150000 },
      ],
    });
    const p3 = makeParty({
      id: 'p-3',
      name: 'جابر',
      balance: 900,
      last_invoice_date: '2026-11-15',
      balances_by_currency: [{ currency: 'SAR', balance: 900 }],
    });

    expect(sortParties([p1, p2, p3], 'name_asc').map(p => p.id)).toEqual(['p-2', 'p-1', 'p-3']);
    expect(sortParties([p1, p2, p3], 'debt_desc', 'SAR').map(p => p.id)).toEqual([
      'p-3',
      'p-1',
      'p-2',
    ]);
    expect(sortParties([p1, p2, p3], 'debt_desc', 'YER').map(p => p.id)).toEqual([
      'p-2',
      'p-1',
      'p-3',
    ]);
    expect(sortParties([p1, p2, p3], 'credit_desc', 'SAR').map(p => p.id)).toEqual([
      'p-2',
      'p-1',
      'p-3',
    ]);
    expect(sortParties([p1, p2, p3], 'activity_desc').map(p => p.id)).toEqual([
      'p-2',
      'p-3',
      'p-1',
    ]);
  });
});
