import { create } from 'zustand';
import { persist } from 'zustand/middleware';

/** Company stamp on printed invoices and vouchers. Optional, off by default, remembers the last choice. */
interface PrintStampState {
  enabled: boolean;
  setEnabled: (value: boolean) => void;
}

export const PRINT_STAMP_SRC = '/assets/alnadary-stamp.png';

export const usePrintStampStore = create<PrintStampState>()(
  persist(
    set => ({
      enabled: false,
      setEnabled: value => {
        set({ enabled: value });
      },
    }),
    { name: 'alnadary-print-stamp' }
  )
);
