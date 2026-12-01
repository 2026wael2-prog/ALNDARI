import { useSyncExternalStore } from 'react';

let openCount = 0;
const listeners = new Set<() => void>();

const emit = (): void => {
  listeners.forEach(l => {
    l();
  });
};

/** Called by FullscreenContainer while a view is maximized. Returns the release function. */
export const registerFullscreen = (): (() => void) => {
  openCount += 1;
  emit();
  return () => {
    openCount = Math.max(0, openCount - 1);
    emit();
  };
};

const subscribe = (cb: () => void): (() => void) => {
  listeners.add(cb);
  return () => {
    listeners.delete(cb);
  };
};

/** True while any fullscreen (maximized) container is open. */
export const useIsAnyFullscreen = (): boolean =>
  useSyncExternalStore(
    subscribe,
    () => openCount > 0,
    () => false
  );
