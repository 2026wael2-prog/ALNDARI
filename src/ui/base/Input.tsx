import React, { type InputHTMLAttributes, forwardRef, useCallback, useId } from 'react';
import { cn } from '../../core/utils';

interface InputProps extends InputHTMLAttributes<HTMLInputElement> {
  label?: string | undefined;
  error?: string | undefined;
  icon?: React.ReactNode | undefined;
  onIconClick?: (() => void) | undefined;
  variant?: 'default' | 'micro' | undefined;
  inputRef?: React.RefObject<HTMLInputElement> | undefined;
}

function renderInputIcon(
  icon: React.ReactNode,
  isMicro: boolean,
  label: string | undefined,
  onIconClick: (() => void) | undefined
): React.ReactNode {
  if (icon === undefined || icon === null) return null;
  const sizedIcon = React.cloneElement(icon as React.ReactElement<{ size?: number }>, {
    size: isMicro ? 14 : 18,
  });
  if (onIconClick !== undefined) {
    return (
      <button
        type="button"
        onClick={onIconClick}
        aria-label={label !== undefined && label !== '' ? `إجراء ${label}` : 'إجراء'}
        className="absolute right-2.5 top-1/2 -translate-y-1/2 cursor-pointer text-[var(--app-text-secondary)] transition-colors hover:text-blue-600 focus:outline-none"
      >
        {sizedIcon}
      </button>
    );
  }
  return (
    <div className="pointer-events-none absolute right-2.5 top-1/2 -translate-y-1/2 text-[var(--app-text-secondary)]">
      {sizedIcon}
    </div>
  );
}

const Input = forwardRef<HTMLInputElement, InputProps>(
  (
    {
      className,
      label,
      error,
      icon,
      onIconClick,
      variant = 'default',
      inputRef,
      onKeyDown,
      step,
      type,
      ...props
    },
    ref
  ) => {
    const isMicro = variant === 'micro';
    const generatedId = useId();
    const inputId = props.id ?? generatedId;
    const errorId = `${inputId}-error`;
    const hasError = error !== undefined && error !== '';
    const hasLabel = label !== undefined && label !== '';
    const hasIcon = icon !== undefined && icon !== null;
    const combinedRef = (ref || inputRef) as React.RefObject<HTMLInputElement>;
    const resolvedStep = type === 'number' && step === undefined ? 'any' : step;

    // Handle keyboard navigation between inputs and decimal comma support for numbers
    const handleKeyDown = useCallback(
      (e: React.KeyboardEvent<HTMLInputElement>) => {
        if (type === 'number' && (e.key === ',' || e.key === '،' || e.key === '٫')) {
          e.preventDefault();
          const target = e.currentTarget;
          if (!target.value.includes('.')) {
            target.value = target.value + '.';
            target.dispatchEvent(new Event('input', { bubbles: true }));
          }
          return;
        }

        if (e.key === 'Enter' && !e.shiftKey) {
          // Find next input in the parent form
          const form = combinedRef.current?.closest('form');
          if (form) {
            const inputs = form.querySelectorAll<HTMLInputElement>(
              'input:not([disabled]):not([type="hidden"]), textarea:not([disabled]), select:not([disabled]), button:not([disabled])'
            );
            const currentIndex = Array.from(inputs).findIndex(
              input => input === combinedRef.current
            );

            if (currentIndex !== -1 && currentIndex < inputs.length - 1) {
              e.preventDefault();
              const nextInput = inputs[currentIndex + 1];
              // If next is a button, click it, otherwise focus it
              if (nextInput.tagName === 'BUTTON') {
                (nextInput as HTMLButtonElement).click();
              } else {
                nextInput.focus();
                // Select all text if it's an input or textarea
                if (nextInput.tagName === 'INPUT' || nextInput.tagName === 'TEXTAREA') {
                  nextInput.select();
                }
              }
            }
          }
        }

        onKeyDown?.(e);
      },
      [combinedRef, onKeyDown, type]
    );

    return (
      <div className="w-full">
        {hasLabel && (
          <label
            htmlFor={inputId}
            className={cn(
              'block px-1 font-bold text-[var(--app-text-secondary)]',
              isMicro ? 'mb-0.5 text-[10px]' : 'mb-1.5 text-xs'
            )}
          >
            {label}
          </label>
        )}
        <div className="relative">
          <input
            ref={combinedRef}
            id={inputId}
            type={type}
            step={resolvedStep}
            onKeyDown={handleKeyDown}
            aria-invalid={hasError ? true : undefined}
            aria-describedby={hasError ? errorId : props['aria-describedby']}
            className={cn(
              'w-full rounded-[var(--radius)] border-[1.5px] border-[var(--app-border-strong,var(--app-border))] bg-[var(--app-input-bg,var(--app-surface))]',
              'font-semibold text-[var(--app-text)] placeholder:text-[var(--app-text-secondary)] placeholder:opacity-80',
              'focus:ring-[var(--accent)]/20 focus:border-[var(--accent)] focus:outline-none focus:ring-2',
              'transition-all duration-200',
              isMicro
                ? 'rounded-[var(--radius)] px-2.5 py-2 text-xs max-md:py-1.5'
                : 'rounded-[var(--radius)] px-3.5 py-2.5 text-sm max-md:py-2 max-md:text-xs',
              hasIcon ? (isMicro ? 'pr-8' : 'pr-9 max-md:pr-8') : 'px-3',
              hasError
                ? 'border-rose-500 ring-rose-500/30 focus:border-rose-500 focus:ring-rose-500/30'
                : '',
              'focus:shadow-sm',
              className
            )}
            {...props}
          />
          {renderInputIcon(icon, isMicro, label, onIconClick)}
        </div>
        {hasError && (
          <p id={errorId} role="alert" className="mt-1 px-1 text-[11px] font-medium text-rose-600">
            {error}
          </p>
        )}
      </div>
    );
  }
);

Input.displayName = 'Input';
export default Input;
