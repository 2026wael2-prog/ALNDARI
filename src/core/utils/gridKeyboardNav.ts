/**
 * Shared Excel-style keyboard navigation helpers for invoice & data-entry grids.
 * Properly handles both RTL text inputs and LTR numeric inputs (e.g. CalculatorInput)
 * as well as `type="number"` inputs where `selectionStart` is `null`.
 */

export const isInputLtr = (target: HTMLInputElement): boolean => {
  if (target.dir === 'ltr') return true;
  if (target.dir === 'rtl') return false;
  if (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
    return window.getComputedStyle(target).direction === 'ltr';
  }
  return false;
};

/**
 * Determines whether pressing ArrowLeft or ArrowRight inside an input cell
 * should move focus to the adjacent column instead of moving the text caret.
 */
export const shouldNavigateHorizontally = (
  target: HTMLInputElement,
  arrow: 'ArrowLeft' | 'ArrowRight',
  modifiers: { ctrlKey: boolean; altKey: boolean }
): boolean => {
  if (target.readOnly || modifiers.ctrlKey || modifiers.altKey) return true;

  const value = target.value ?? '';
  if (value.trim() === '') return true;

  const { selectionStart, selectionEnd } = target;
  // Inputs like type="number" return null for selectionStart/selectionEnd: always allow navigation
  if (selectionStart === null || selectionEnd === null) return true;

  // When the entire cell value is selected (e.g., right after focusing a cell), move immediately
  if (selectionStart === 0 && selectionEnd === value.length) return true;

  const isAtStart = selectionStart === 0 && selectionEnd === 0;
  const isAtEnd = selectionStart === value.length && selectionEnd === value.length;
  const ltr = isInputLtr(target);

  if (arrow === 'ArrowLeft') {
    // Visual left edge is start(0) for LTR inputs and end(len) for RTL inputs
    return ltr ? isAtStart : isAtEnd;
  }

  // ArrowRight: visual right edge is end(len) for LTR inputs and start(0) for RTL inputs
  return ltr ? isAtEnd : isAtStart;
};

/**
 * Synchronously focuses and selects a grid cell identified by `data-row-index` and `data-col-field`.
 */
export const focusGridCell = (
  container: HTMLElement | null,
  rowIndex: number,
  colField: string
): boolean => {
  const cell =
    container?.querySelector<HTMLInputElement>(
      `[data-row-index="${String(rowIndex)}"][data-col-field="${colField}"]`
    ) ?? null;
  if (!cell) return false;

  cell.focus();
  try {
    cell.select();
  } catch {
    // Some input types do not support select()
  }
  if (typeof cell.scrollIntoView === 'function') {
    cell.scrollIntoView({ block: 'nearest', inline: 'nearest' });
  }
  return true;
};

/**
 * Focuses a newly appended row cell on the next animation frame (with a short fallback).
 */
export const focusGridCellAfterRender = (
  getContainer: () => HTMLElement | null,
  rowIndex: number,
  colField: string
): void => {
  const attempt = () => {
    if (!focusGridCell(getContainer(), rowIndex, colField)) {
      window.setTimeout(() => {
        focusGridCell(getContainer(), rowIndex, colField);
      }, 30);
    }
  };

  if (typeof window !== 'undefined' && typeof window.requestAnimationFrame === 'function') {
    window.requestAnimationFrame(attempt);
  } else {
    window.setTimeout(attempt, 20);
  }
};
