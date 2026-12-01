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

/** Pending "add the stamp?" question shown right before any invoice or voucher is printed or exported. */
interface PrintStampPromptState {
  open: boolean;
  resolve: ((proceed: boolean) => void) | null;
}

export const usePrintStampPromptStore = create<PrintStampPromptState>()(() => ({
  open: false,
  resolve: null,
}));

/**
 * Asks whether to add the stamp. Resolves true when the user picked an option (stored in
 * usePrintStampStore) and the sheets had time to re-render, false when they cancelled.
 */
export const askPrintStamp = (): Promise<boolean> =>
  new Promise<boolean>(resolve => {
    const previous = usePrintStampPromptStore.getState().resolve;
    previous?.(false);
    usePrintStampPromptStore.setState({ open: true, resolve });
  });
