import { beforeEach, describe, expect, it, vi } from 'vitest';

const recordedFilters: Array<Array<{ method: string; args: unknown[] }>> = [];

vi.mock('../../../lib/supabaseClient', () => {
  const createChain = () => {
    const calls: Array<{ method: string; args: unknown[] }> = [];
    recordedFilters.push(calls);
    const chain: Record<string, unknown> = {
      select: (...args: unknown[]) => {
        calls.push({ method: 'select', args });
        return chain;
      },
      eq: (...args: unknown[]) => {
        calls.push({ method: 'eq', args });
        return chain;
      },
      neq: (...args: unknown[]) => {
        calls.push({ method: 'neq', args });
        return chain;
      },
      in: (...args: unknown[]) => {
        calls.push({ method: 'in', args });
        return chain;
      },
      is: (...args: unknown[]) => {
        calls.push({ method: 'is', args });
        return chain;
      },
      ilike: (...args: unknown[]) => {
        calls.push({ method: 'ilike', args });
        return chain;
      },
      limit: (...args: unknown[]) => {
        calls.push({ method: 'limit', args });
        return chain;
      },
      then: (resolve: (val: { data: unknown[] }) => unknown) =>
        Promise.resolve({ data: [] }).then(resolve),
    };
    return chain;
  };

  return {
    supabase: {
      from: () => createChain(),
    },
  };
});

import { validateAndSanitizePartyData } from './partyValidationService';

describe('validateAndSanitizePartyData (Section 9 Per-Branch Scope)', () => {
  beforeEach(() => {
    recordedFilters.length = 0;
  });

  it('scopes name, phone, and tax_number uniqueness by branch_id for suppliers (allows independent branch supplier identities)', async () => {
    await validateAndSanitizePartyData(
      'comp-1',
      {
        name: 'شركة النور للتوريد',
        type: 'supplier',
        phone: '0501234567',
        tax_number: '300123456700003',
        status: 'active',
        branch_id: 'branch-b2',
      },
      undefined,
      'branch-b2'
    );

    // Three duplicate queries executed: name, phone, tax_number
    expect(recordedFilters).toHaveLength(3);
    for (const calls of recordedFilters) {
      expect(calls.some(c => c.method === 'eq' && c.args[0] === 'branch_id' && c.args[1] === 'branch-b2')).toBe(true);
    }
  });

  it('scopes name, phone, and tax_number uniqueness by branch_id for customers too', async () => {
    await validateAndSanitizePartyData(
      'comp-1',
      {
        name: 'محمد التجاري',
        type: 'customer',
        phone: '0559998887',
        tax_number: '310999888700003',
        status: 'active',
      },
      undefined,
      'branch-b1'
    );

    expect(recordedFilters).toHaveLength(3);
    for (const calls of recordedFilters) {
      expect(calls.some(c => c.method === 'eq' && c.args[0] === 'branch_id' && c.args[1] === 'branch-b1')).toBe(true);
    }
  });
});
