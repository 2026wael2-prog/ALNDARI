// تحميل تدريجي للقوائم الطويلة على الهاتف فقط (أقل من 640px). على الشاشات الأكبر تُعرض القائمة كاملة.
import { useEffect, useState } from 'react';
import type { FC } from 'react';

const PHONE_QUERY = '(max-width: 639px)';

const isPhone = (): boolean =>
  typeof window !== 'undefined' && typeof window.matchMedia === 'function' && window.matchMedia(PHONE_QUERY).matches;

export const useIncrementalList = <T,>(items: T[], resetKey: string, pageSize = 30) => {
  const [count, setCount] = useState(pageSize);
  const [phone, setPhone] = useState(isPhone());

  useEffect(() => {
    setCount(pageSize);
  }, [resetKey, pageSize]);

  useEffect(() => {
    if (typeof window.matchMedia !== 'function') return undefined;
    const mq = window.matchMedia(PHONE_QUERY);
    const onChange = (): void => { setPhone(mq.matches); };
    mq.addEventListener('change', onChange);
    return () => { mq.removeEventListener('change', onChange); };
  }, []);

  const visible = phone ? items.slice(0, count) : items;
  const hasMore = phone && items.length > count;
  return {
    visible,
    hasMore,
    shown: visible.length,
    total: items.length,
    showMore: () => { setCount(c => c + pageSize); },
  };
};

export const ShowMoreButton: FC<{ shown: number; total: number; onClick: () => void }> = ({ shown, total, onClick }) => (
  <div className="p-3 text-center sm:hidden">
    <button
      type="button"
      onClick={onClick}
      className="min-h-[44px] w-full rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] text-sm font-bold text-blue-600"
    >
      عرض المزيد ({shown} من {total})
    </button>
  </div>
);
