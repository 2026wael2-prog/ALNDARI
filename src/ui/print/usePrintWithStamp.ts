import { useCallback, useRef } from 'react';
import { askPrintStamp } from './printStampStore';

/**
 * Wraps a print or PDF action so the user is first offered "إضافة الختم".
 * The returned function keeps a stable identity across renders.
 */
export function usePrintWithStamp<A extends unknown[]>(
  action: (...args: A) => unknown
): (...args: A) => Promise<void> {
  const ref = useRef(action);
  ref.current = action;
  return useCallback(async (...args: A) => {
    const proceed = await askPrintStamp();
    if (!proceed) return;
    await ref.current(...args);
  }, []);
}
