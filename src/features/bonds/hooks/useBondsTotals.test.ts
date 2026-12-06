import { describe, expect, it } from 'vitest';
import { toBondBaseAmount } from './useBondsTotals';
import type { Bond } from '../types';

const baseBond = (overrides: Partial<Bond>): Bond => ({
  id: 'bond-1',
  payment_number: 'REC-100',
  date: '2026-12-05',
  description: 'اختبار عملات',
  amount: 41000,
  currency_code: 'SAR',
  type: 'receipt',
  account_name: 'الصندوق الرئيسي',
  status: 'posted',
  ...overrides,
});

describe('toBondBaseAmount', () => {
  it('prefers server base_amount when provided', () => {
    expect(
      toBondBaseAmount(
        baseBond({ amount: 41000, currency_code: 'YER', exchange_rate: 1, base_amount: 100 })
      )
    ).toBe(100);
  });

  it('converts YER properly when exchange_rate is valid', () => {
    expect(
      toBondBaseAmount(
        baseBond({ amount: 41000, currency_code: 'YER', exchange_rate: 410 })
      )
    ).toBe(100);
  });

  it('never leaks raw foreign amount as SAR when exchange_rate is missing or invalid', () => {
    expect(
      toBondBaseAmount(
        baseBond({ amount: 41000, currency_code: 'YER' })
      )
    ).toBe(0);
    expect(
      toBondBaseAmount(
        baseBond({ amount: 500, currency_code: 'USD', exchange_rate: 0 })
      )
    ).toBe(0);
  });
});
