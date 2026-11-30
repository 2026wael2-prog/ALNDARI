import { useCallback, useEffect, useState } from 'react';
import type { DashboardPeriod } from '../types';

const KEY = 'alndari:dailySalesTarget';

const read = (): number => {
  try {
    const v = Number(localStorage.getItem(KEY));
    return Number.isFinite(v) && v > 0 ? v : 0;
  } catch {
    return 0;
  }
};

/** Number of days a daily target is multiplied by for a period (0 = no target for it). */
export const daysInPeriod = (period: DashboardPeriod, now = new Date()): number => {
  switch (period) {
    case 'today':
      return 1;
    case 'last_7_days':
      return 7;
    case 'this_month':
      return new Date(now.getFullYear(), now.getMonth() + 1, 0).getDate();
    case 'this_year':
      return 365;
    default:
      return 0;
  }
};

/**
 * Real, user-set daily sales target (stored on this device).
 * Returns 0 when none is set so the UI can say so instead of inventing one.
 */
export const useSalesTarget = (
  period: DashboardPeriod
): {
  dailyTarget: number;
  periodTarget: number;
  supported: boolean;
  setDailyTarget: (v: number) => void;
} => {
  const [daily, setDaily] = useState<number>(read);

  useEffect(() => {
    const onStorage = (): void => {
      setDaily(read());
    };
    window.addEventListener('storage', onStorage);
    return (): void => {
      window.removeEventListener('storage', onStorage);
    };
  }, []);

  const setDailyTarget = useCallback((v: number): void => {
    const n = Number.isFinite(v) && v > 0 ? Math.round(v) : 0;
    try {
      if (n > 0) localStorage.setItem(KEY, String(n));
      else localStorage.removeItem(KEY);
    } catch {
      /* storage unavailable */
    }
    setDaily(n);
  }, []);

  const days = daysInPeriod(period);
  return { dailyTarget: daily, periodTarget: daily * days, supported: days > 0, setDailyTarget };
};
