import { describe, it, expect, vi, beforeEach } from 'vitest';
import { reportsService } from './service';

const { supabaseMock } = vi.hoisted(() => ({ supabaseMock: { rpc: vi.fn(), from: vi.fn() } }));

vi.mock('../../lib/supabaseClient', () => ({ supabase: supabaseMock }));

/** Mock `supabase.from('companies').select(...).eq(...).maybeSingle()` */
const mockCompany = (baseCurrency: string) => {
  const maybeSingle = vi.fn().mockResolvedValue({ data: { base_currency: baseCurrency }, error: null });
  const eq = vi.fn(() => ({ maybeSingle }));
  const select = vi.fn(() => ({ eq }));
  supabaseMock.from.mockReturnValue({ select });
  return { maybeSingle, select, eq };
};

describe('reportsService.getDebtReport', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('calls report_debts (not report_debt_aging) and maps summary + debts in base currency', async () => {
    mockCompany('SAR');
    supabaseMock.rpc.mockResolvedValue({
      data: {
        summary: { receivables: 1000, payables: 400 },
        debts: [
          { id: 'p1', name: 'عميل أ', type: 'customer', remaining_amount: 600 },
          { id: 'p2', name: 'مورد ب', type: 'supplier', remaining_amount: -400 },
          { id: 'p3', name: 'جهة مزدوجة', type: 'both', remaining_amount: 400 },
          { id: 'p4', name: 'مورد دائن', type: 'both', remaining_amount: -50 },
        ],
      },
      error: null,
    });

    const result = await reportsService.getDebtReport('c1');

    expect(supabaseMock.rpc).toHaveBeenCalledWith('report_debts', {
      p_company_id: 'c1',
      p_branch_id: null,
    });
    expect(result.summary.receivables).toBe(1000);
    expect(result.summary.payables).toBe(400);
    expect(result.summary.currency).toBe('SAR');

    // 'both' rows are split by the sign of the balance.
    expect(result.debts).toHaveLength(4);
    const bothPositive = result.debts.find((d) => d.id === 'p3');
    const bothNegative = result.debts.find((d) => d.id === 'p4');
    expect(bothPositive?.type).toBe('customer');
    expect(bothNegative?.type).toBe('supplier');
    // Supplier rows keep the NEGATIVE remaining_amount (DebtReportView filters < 0).
    expect(bothNegative?.remaining_amount).toBe(-50);
    // Debts are expressed in the company's base currency.
    expect(bothPositive?.currency).toBe('SAR');
  });

  it('uses the company base currency for the summary and rows', async () => {
    mockCompany('USD');
    supabaseMock.rpc.mockResolvedValue({
      data: {
        summary: { receivables: 100, payables: 20 },
        debts: [{ id: 'p1', name: 'عميل', type: 'customer', remaining_amount: 100 }],
      },
      error: null,
    });

    const result = await reportsService.getDebtReport('c1');

    expect(result.summary.currency).toBe('USD');
    expect(result.debts[0]?.currency).toBe('USD');
  });

  it('returns empty stats when the RPC returns null data', async () => {
    mockCompany('SAR');
    supabaseMock.rpc.mockResolvedValue({ data: null, error: null });

    const result = await reportsService.getDebtReport('c1');

    expect(result.summary.receivables).toBe(0);
    expect(result.summary.payables).toBe(0);
    expect(result.debts).toEqual([]);
  });
});

describe('reportsService.getTrialBalance', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('paginates report_trial_balance via fetchAllRpcPages so >1000 rows are never truncated', async () => {
    const firstPage = Array.from({ length: 1000 }, (_, i) => ({
      account_id: `acc-${i}`,
      account_code: String(1000 + i),
      account_name: `حساب ${i}`,
      account_type: 'asset',
      total_debit: 10,
      total_credit: 0,
      balance: 10,
    }));
    const secondPage = Array.from({ length: 250 }, (_, i) => ({
      account_id: `acc-${1000 + i}`,
      account_code: String(2000 + i),
      account_name: `حساب إضافي ${i}`,
      account_type: 'liability',
      total_debit: 0,
      total_credit: 40,
      balance: -40,
    }));

    const rangeMock = vi
      .fn()
      .mockResolvedValueOnce({ data: firstPage, error: null })
      .mockResolvedValueOnce({ data: secondPage, error: null });
    const orderMock = vi.fn(() => ({
      order: vi.fn(() => ({ range: rangeMock })),
    }));
    supabaseMock.rpc.mockReturnValue({ order: orderMock });

    const rows = await reportsService.getTrialBalance('c1', '2026-01-01', '2026-11-29');

    expect(supabaseMock.rpc).toHaveBeenCalledTimes(2);
    expect(supabaseMock.rpc).toHaveBeenCalledWith('report_trial_balance', {
      p_company_id: 'c1',
      p_from: '2026-01-01',
      p_to: '2026-11-29',
    });
    expect(rangeMock).toHaveBeenNthCalledWith(1, 0, 999);
    expect(rangeMock).toHaveBeenNthCalledWith(2, 1000, 1999);
    expect(rows).toHaveLength(1250);
    expect(rows[0]?.code).toBe('1000');
    expect(rows[1249]?.netBalance).toBe(-40);
  });
});
