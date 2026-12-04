// تفضيل إخفاء المكونات غير الضرورية في وضع الهاتف.
// يُطبَّق عبر خاصية على <html> وقاعدة CSS داخل media query للهاتف فقط،
// فلا يتأثر سطح المكتب ولا البيانات.
import { create } from 'zustand';
import { persist } from 'zustand/middleware';

interface DeclutterState {
  hideOnPhone: boolean;
  setHideOnPhone: (value: boolean) => void;
}

const applyAttribute = (hide: boolean): void => {
  if (typeof document === 'undefined') return;
  if (hide) document.documentElement.setAttribute('data-declutter', 'true');
  else document.documentElement.removeAttribute('data-declutter');
};

export const useDeclutterStore = create<DeclutterState>()(
  persist(
    set => ({
      hideOnPhone: true,
      setHideOnPhone: value => {
        applyAttribute(value);
        set({ hideOnPhone: value });
      },
    }),
    {
      name: 'alndari-declutter-pref',
      onRehydrateStorage: () => state => {
        applyAttribute(state?.hideOnPhone ?? true);
      },
    }
  )
);

applyAttribute(useDeclutterStore.getState().hideOnPhone);
