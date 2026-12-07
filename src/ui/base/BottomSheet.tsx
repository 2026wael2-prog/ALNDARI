
import type React from 'react';
import { useEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { X } from 'lucide-react';
import { cn } from '../../core/utils';

export interface BottomSheetProps {
  isOpen: boolean;
  onClose: () => void;
  title?: string;
  children: React.ReactNode;
  height?: 'auto' | '25%' | '50%' | '75%' | '90%';
  showHandle?: boolean;
}

const heightMap: Record<string, string> = {
  auto: 'h-auto max-h-[92dvh]',
  '25%': 'h-[25dvh]',
  '50%': 'h-[50dvh]',
  '75%': 'h-[75dvh]',
  '90%': 'h-[92dvh]',
};

function useBottomSheetEffect(
  isOpen: boolean,
  onCloseRef: React.RefObject<() => void>,
  setIsAnimating: (animating: boolean) => void
): void {
  useEffect(() => {
    if (isOpen) {
      setIsAnimating(true);
      const prevOverflow = document.body.style.overflow;
      document.body.style.overflow = 'hidden';
      const handleKeyDown = (e: KeyboardEvent): void => {
        if (e.key === 'Escape') {
          e.stopPropagation();
          onCloseRef.current();
        }
      };
      window.addEventListener('keydown', handleKeyDown);
      return (): void => {
        window.removeEventListener('keydown', handleKeyDown);
        document.body.style.overflow = prevOverflow;
      };
    }
    const timer = setTimeout(() => {
      setIsAnimating(false);
    }, 300);
    return (): void => {
      clearTimeout(timer);
    };
  }, [isOpen, onCloseRef, setIsAnimating]);
}

const BottomSheet: React.FC<BottomSheetProps> = ({
  isOpen,
  onClose,
  title,
  children,
  height = 'auto',
  showHandle = true,
}) => {
  const [isAnimating, setIsAnimating] = useState(false);
  const sheetRef = useRef<HTMLDivElement>(null);
  const contentRef = useRef<HTMLDivElement>(null);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const touchStartY = useRef(0);
  const touchMoveY = useRef(0);
  const swipeClosedRef = useRef(false);

  useBottomSheetEffect(isOpen, onCloseRef, setIsAnimating);

  if (!isOpen && !isAnimating) return null;

  const handleTouchStart = (e: React.TouchEvent): void => {
    touchStartY.current = e.touches[0].clientY;
    swipeClosedRef.current = false;
  };

  const handleTouchMove = (e: React.TouchEvent): void => {
    if (swipeClosedRef.current) return;
    touchMoveY.current = e.touches[0].clientY;
    const delta = touchMoveY.current - touchStartY.current;
    if ((contentRef.current?.scrollTop ?? 0) <= 0 && delta > 80) {
      swipeClosedRef.current = true;
      onClose();
    }
  };

  return createPortal(
    <div
      data-theme-scope="app"
      className="fixed inset-0 z-[200] flex items-end justify-center"
      onClick={onClose}
    >
      {/* Backdrop */}
      <div
        className={cn(
          'absolute inset-0 bg-slate-950/50 backdrop-blur-sm transition-opacity duration-300',
          isOpen ? 'opacity-100' : 'opacity-0',
        )}
      />

      {/* Sheet */}
      <div
        ref={sheetRef}
        role="dialog"
        aria-modal="true"
        aria-label={title || 'قائمة الإجراءات'}
        onTouchStart={handleTouchStart}
        onTouchMove={handleTouchMove}
        onClick={(e) => { e.stopPropagation(); }}
        className={cn(
          'relative w-full bg-[var(--app-surface)] shadow-2xl flex flex-col transition-transform duration-300 ease-out rounded-t-2xl border-t border-[var(--app-border)]',
          heightMap[height] || 'h-[50dvh]',
          isOpen ? 'translate-y-0' : 'translate-y-full',
        )}
      >
        {/* Handle */}
        {showHandle && (
          <div className="flex-shrink-0 pt-3 pb-1 flex justify-center">
            <div className="w-10 h-1 rounded-full bg-[var(--app-border)]" />
          </div>
        )}

        {/* Header */}
        {title && (
          <div className="flex shrink-0 items-center justify-between border-b border-[var(--app-border)] px-4 py-2.5">
            <h3 className="text-sm font-bold text-[var(--app-text)]">{title}</h3>
            <button
              onClick={onClose}
              aria-label="إغلاق"
              className="rounded-lg p-1.5 text-[var(--app-text-secondary)] transition-colors hover:bg-[var(--app-surface-hover)]"
            >
              <X size={18} />
            </button>
          </div>
        )}

        {/* Content */}
        <div
          ref={contentRef}
          className="custom-scrollbar flex-1 overflow-y-auto px-3.5 pb-[max(1rem,env(safe-area-inset-bottom))] pt-3 sm:px-5"
        >
          {children}
        </div>
      </div>
    </div>,
    document.body,
  );
};

export default BottomSheet;
