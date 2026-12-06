import { describe, it, expect } from 'vitest';
import { shouldNavigateHorizontally } from './gridKeyboardNav';

const makeInput = (opts: {
  value: string;
  dir?: 'ltr' | 'rtl';
  readOnly?: boolean;
  selectionStart?: number | null;
  selectionEnd?: number | null;
}): HTMLInputElement => {
  const el = document.createElement('input');
  el.type = 'text';
  el.value = opts.value;
  if (opts.dir) el.dir = opts.dir;
  if (opts.readOnly) el.readOnly = true;
  if (opts.selectionStart === null) {
    Object.defineProperty(el, 'selectionStart', { value: null });
    Object.defineProperty(el, 'selectionEnd', { value: null });
  } else if (opts.selectionStart !== undefined && opts.selectionEnd !== undefined) {
    el.setSelectionRange(opts.selectionStart, opts.selectionEnd);
  }
  return el;
};

describe('shouldNavigateHorizontally', () => {
  const noMod = { ctrlKey: false, altKey: false };

  it('moves immediately on readOnly, empty, full-selection, or null-selection inputs', () => {
    expect(shouldNavigateHorizontally(makeInput({ value: 'صنف', readOnly: true }), 'ArrowLeft', noMod)).toBe(true);
    expect(shouldNavigateHorizontally(makeInput({ value: '' }), 'ArrowRight', noMod)).toBe(true);
    expect(
      shouldNavigateHorizontally(makeInput({ value: '150', dir: 'ltr', selectionStart: 0, selectionEnd: 3 }), 'ArrowLeft', noMod)
    ).toBe(true);
    expect(
      shouldNavigateHorizontally(makeInput({ value: '150', dir: 'ltr', selectionStart: null, selectionEnd: null }), 'ArrowRight', noMod)
    ).toBe(true);
  });

  it('respects visual boundaries in LTR numeric cells (CalculatorInput)', () => {
    // Caret at end (right visual edge of "150"): ArrowRight leaves cell, ArrowLeft moves caret inside
    const atRightEdge = makeInput({ value: '150', dir: 'ltr', selectionStart: 3, selectionEnd: 3 });
    expect(shouldNavigateHorizontally(atRightEdge, 'ArrowRight', noMod)).toBe(true);
    expect(shouldNavigateHorizontally(atRightEdge, 'ArrowLeft', noMod)).toBe(false);

    // Caret at start (left visual edge of "150"): ArrowLeft leaves cell, ArrowRight moves caret inside
    const atLeftEdge = makeInput({ value: '150', dir: 'ltr', selectionStart: 0, selectionEnd: 0 });
    expect(shouldNavigateHorizontally(atLeftEdge, 'ArrowLeft', noMod)).toBe(true);
    expect(shouldNavigateHorizontally(atLeftEdge, 'ArrowRight', noMod)).toBe(false);
  });

  it('respects visual boundaries in RTL text cells', () => {
    // In RTL, end(len) is visual left edge and start(0) is visual right edge
    const atLeftEdgeRtl = makeInput({ value: 'فلتر', dir: 'rtl', selectionStart: 4, selectionEnd: 4 });
    expect(shouldNavigateHorizontally(atLeftEdgeRtl, 'ArrowLeft', noMod)).toBe(true);
    expect(shouldNavigateHorizontally(atLeftEdgeRtl, 'ArrowRight', noMod)).toBe(false);

    const atRightEdgeRtl = makeInput({ value: 'فلتر', dir: 'rtl', selectionStart: 0, selectionEnd: 0 });
    expect(shouldNavigateHorizontally(atRightEdgeRtl, 'ArrowRight', noMod)).toBe(true);
    expect(shouldNavigateHorizontally(atRightEdgeRtl, 'ArrowLeft', noMod)).toBe(false);
  });
});
