// تفضيل إخفاء البطاقات الإحصائية في وضع الهاتف.
// يُطبَّق عبر خاصية على <html> وقاعدة CSS داخل media query للهاتف فقط،
// فلا يتأثر سطح المكتب.
import { create } from 'zustand';
import { persist } from 'zustand/middleware';

interface StatCardsState {
  hideOnPhone: boolean;
  setHideOnPhone: (value: boolean) => void;
}

const applyAttribute = (hide: boolean): void => {
  if (typeof document === 'undefined') return;
  if (hide) document.documentElement.setAttribute('data-hide-stats', 'true');
  else document.documentElement.removeAttribute('data-hide-stats');
};

export const useStatCardsStore = create<StatCardsState>()(
  persist(
    set => ({
      hideOnPhone: true,
      setHideOnPhone: value => {
        applyAttribute(value);
        set({ hideOnPhone: value });
      },
    }),
    {
      name: 'alndari-stat-cards-pref',
      onRehydrateStorage: () => state => {
        applyAttribute(state?.hideOnPhone ?? true);
      },
    }
  )
);

applyAttribute(useStatCardsStore.getState().hideOnPhone);
