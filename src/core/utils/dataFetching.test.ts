import { describe, expect, it, vi } from 'vitest';
import { fetchAllQueryPages, fetchAllRpcPages } from './dataFetching';

describe('fetchAllQueryPages', () => {
  it('short-circuits on a single partial page without extra queries', async () => {
    const queryFn = vi.fn((from: number, to: number) => {
      expect(from).toBe(0);
      expect(to).toBe(999);
      return Promise.resolve({ data: [{ id: '1' }, { id: '2' }], error: null });
    });

    const result = await fetchAllQueryPages(queryFn);
    expect(result.error).toBeNull();
    expect(result.data).toHaveLength(2);
    expect(queryFn).toHaveBeenCalledTimes(1);
  });

  it('paginates multiple 1,000-row slices cleanly until final partial page (2250 rows)', async () => {
    const queryFn = vi.fn((from: number, to: number) => {
      expect(to - from + 1).toBe(1000);
      if (from === 0 || from === 1000) {
        return Promise.resolve({
          data: Array.from({ length: 1000 }, (_, i) => ({ id: from + i })),
          error: null,
        });
      }
      return Promise.resolve({
        data: Array.from({ length: 250 }, (_, i) => ({ id: from + i })),
        error: null,
      });
    });

    const result = await fetchAllQueryPages(queryFn);
    expect(result.error).toBeNull();
    expect(result.data).toHaveLength(2250);
    expect(queryFn).toHaveBeenCalledTimes(3);
  });

  it('propagates first-page error without swallowing it', async () => {
    const err = { message: 'db error' };
    const result = await fetchAllQueryPages(() => Promise.resolve({ data: null, error: err }));
    expect(result.error).toBe(err);
    expect(result.data).toEqual([]);
  });

  it('respects maxPages safety cap', async () => {
    const queryFn = vi.fn((from: number) =>
      Promise.resolve({
        data: Array.from({ length: 5 }, (_, i) => ({ id: from + i })),
        error: null,
      })
    );

    const result = await fetchAllQueryPages(queryFn, { pageSize: 5, maxPages: 3 });
    expect(result.error).toBeNull();
    expect(result.data).toHaveLength(15);
    expect(queryFn).toHaveBeenCalledTimes(3);
  });

  it('propagates second-page error instead of masking partial data with error: null', async () => {
    const page2Err = { message: 'timeout on page 2' };
    const queryFn = vi.fn((from: number) => {
      if (from === 0) {
        return Promise.resolve({
          data: Array.from({ length: 1000 }, (_, i) => ({ id: i })),
          error: null,
        });
      }
      return Promise.resolve({ data: null, error: page2Err });
    });

    const result = await fetchAllQueryPages(queryFn);
    expect(result.error).toBe(page2Err);
    expect(result.data).toHaveLength(1000);
  });
});

describe('fetchAllRpcPages', () => {
  it('propagates second-page RPC error instead of silently returning truncated rows with error: null', async () => {
    const rpcErr = { message: 'rpc statement timeout on page 2' };
    const calls: Array<{ from: number; to: number }> = [];
    const mockClient = {
      rpc: () => ({
        order: function () {
          return this;
        },
        range: (from: number, to: number) => {
          calls.push({ from, to });
          if (from === 0) {
            return Promise.resolve({
              data: Array.from({ length: 1000 }, (_, i) => ({ party_id: `p-${String(i)}` })),
              error: null,
            });
          }
          return Promise.resolve({ data: null, error: rpcErr });
        },
      }),
    };

    const res = await fetchAllRpcPages(mockClient, 'fn_canonical_party_balances', {}, ['party_id']);
    expect(calls).toHaveLength(2);
    expect(res.error).toBe(rpcErr);
    expect(res.data).toHaveLength(1000);
  });
});
