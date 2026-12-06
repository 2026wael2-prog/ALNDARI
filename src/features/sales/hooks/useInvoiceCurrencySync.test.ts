import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderHook, act } from '@testing-library/react';
import { useSalesStore } from '../store';
import { useInvoiceCurrencySync } from './useInvoiceCurrencySync';

const MOCK_ACCOUNTS = [
  { id: 'acc-yer', code: '101006', name_ar: 'صندوق الريال اليمني', currency_code: 'YER', is_active: true },
  { id: 'acc-sar', code: '101007', name_ar: 'صندوق الريال السعودي', currency_code: 'SAR', is_active: true },
];

const MOCK_WAREHOUSES = [
  { id: 'wh-1', name_ar: 'المستودع الرئيسي', is_primary: true },
];

vi.mock('../../accounting/hooks/index', () => ({
  usePaymentAccounts: () => ({ data: MOCK_ACCOUNTS }),
}));

vi.mock('../../inventory/hooks/useInventoryManagement', () => ({
  useWarehouses: () => ({ data: MOCK_WAREHOUSES }),
}));

vi.mock('../../settings/hooks', () => ({
  useCurrencies: () => ({
    currencies: {
      data: [
        { code: 'SAR', exchange_operator: 'multiply' },
        { code: 'YER', exchange_operator: 'divide' },
      ],
    },
    rates: {
      data: [{ currency_code: 'YER', rate_to_base: 430 }],
    },
  }),
}));

describe('useInvoiceCurrencySync', () => {
  beforeEach(() => {
    useSalesStore.getState().resetCart();
  });

  it('preserves SAR currency and binds SAR cashbox without auto-converting to YER', () => {
    const { result } = renderHook(() => useInvoiceCurrencySync());

    const state = useSalesStore.getState();
    expect(state.currency).toBe('SAR');
    expect(state.exchangeRate).toBe(1);
    expect(state.exchangeOperator).toBe('multiply');
    expect(state.cashboxId).toBe('acc-sar');
    expect(result.current.paymentAccounts).toHaveLength(2);
  });

  it('switches tightly between YER and SAR cashboxes on explicit user currency change', () => {
    const { result } = renderHook(() => useInvoiceCurrencySync());

    act(() => {
      result.current.handleCurrencyChange('YER');
    });

    expect(useSalesStore.getState().currency).toBe('YER');
    expect(useSalesStore.getState().cashboxId).toBe('acc-yer');
    expect(useSalesStore.getState().exchangeOperator).toBe('divide');

    act(() => {
      result.current.handleCurrencyChange('SAR');
    });

    expect(useSalesStore.getState().currency).toBe('SAR');
    expect(useSalesStore.getState().exchangeRate).toBe(1);
    expect(useSalesStore.getState().exchangeOperator).toBe('multiply');
    expect(useSalesStore.getState().cashboxId).toBe('acc-sar');
  });
});
