import { describe, expect, it, vi } from 'vitest';
import { fetchAllQueryPages } from './dataFetching';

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
});
