import { describe, it, expect, vi } from 'vitest';

vi.mock('../../../lib/supabaseClient', () => ({
  supabase: {
    functions: { invoke: vi.fn() },
    rpc: vi.fn(),
    from: vi.fn(),
  },
}));

vi.mock('../../../core/utils/logger', () => ({
  logger: { warn: vi.fn(), error: vi.fn(), info: vi.fn() },
}));

import { mapVehicleProductRows, formatVinDecodeError } from './index';

describe('mapVehicleProductRows', () => {
  it('sums nested product_stock quantities and strips product_stock', () => {
    const rows = [
      {
        id: 'link-1',
        vehicle_id: 'v1',
        product_id: 'p1',
        fitment_status: 'CONFIRMED',
        source: 'vin_extract',
        product: {
          id: 'p1',
          name_ar: 'فلتر زيت تويوتا',
          sku: 'VIN-04152',
          part_number: '04152-YZZA1',
          brand: 'TOYOTA',
          sale_price: 45,
          cost_price: 25,
          status: 'active',
          product_stock: [{ quantity: 4 }, { quantity: 6 }, { quantity: null }],
        },
      },
    ];

    const mapped = mapVehicleProductRows(rows);
    expect(mapped).toHaveLength(1);
    expect(mapped[0].product?.name_ar).toBe('فلتر زيت تويوتا');
    expect(mapped[0].product?.quantity).toBe(10);
    expect('product_stock' in (mapped[0].product ?? {})).toBe(false);
  });

  it('defaults quantity to 0 when product_stock is empty or missing', () => {
    const rows = [
      {
        id: 'link-2',
        vehicle_id: 'v1',
        product_id: 'p2',
        fitment_status: 'POSSIBLE',
        source: 'manual',
        product: {
          id: 'p2',
          name_ar: 'بواجي',
          sku: 'SKU-2',
          part_number: '90919-01253',
          brand: 'TOYOTA',
          sale_price: 20,
          cost_price: 12,
          status: 'active',
          product_stock: [],
        },
      },
    ];

    const mapped = mapVehicleProductRows(rows);
    expect(mapped[0].product?.quantity).toBe(0);
  });

  it('preserves product: null gracefully', () => {
    const rows = [
      {
        id: 'link-3',
        vehicle_id: 'v1',
        product_id: 'p3',
        fitment_status: 'POSSIBLE',
        source: 'manual',
        product: null,
      },
    ];

    const mapped = mapVehicleProductRows(rows);
    expect(mapped[0].product).toBeNull();
  });
});

describe('formatVinDecodeError', () => {
  it('maps 429 / RATE_LIMIT errors to Arabic rate-limit message', () => {
    expect(formatVinDecodeError({ status: 429, message: 'Too Many Requests' })).toContain(
      'تم تجاوز الحد المسموح'
    );
    expect(formatVinDecodeError({ context: { status: 429, code: 'RATE_LIMIT' } })).toContain(
      'تم تجاوز الحد المسموح'
    );
  });

  it('maps 401 / UNAUTHORIZED errors to Arabic auth message', () => {
    expect(formatVinDecodeError({ context: { status: 401 } })).toContain('انتهت جلسة الدخول');
  });

  it('maps 400 / INVALID_VIN errors to Arabic invalid VIN message', () => {
    expect(formatVinDecodeError({ context: { status: 400, code: 'INVALID_VIN' } })).toContain(
      'رقم الشاصي غير صالح'
    );
  });

  it('maps network / fetch errors to Arabic connectivity message', () => {
    const fetchErr = new Error('Failed to send a request to the Edge Function');
    fetchErr.name = 'FunctionsFetchError';
    expect(formatVinDecodeError(fetchErr)).toContain('تعذر الاتصال بخدمة فك الشاصي');
  });

  it('falls back to generic Arabic error for unknown shapes', () => {
    expect(formatVinDecodeError(new Error('unexpected'))).toBe('فشل فك الشاصي، حاول مرة أخرى');
  });
});
