import React from 'react';
import { render, screen } from '@testing-library/react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import ExcelTable, { type Column } from '../ExcelTable';
import { ExcelTableResizeHandles } from '../ExcelTableResizeHandles';

interface TestItem {
  id: string;
  name: string;
  price: number;
}

const mockColumns: Column<TestItem>[] = [
  { header: 'الاسم', accessor: row => row.name, accessorKey: 'name' },
  { header: 'السعر', accessor: row => row.price, accessorKey: 'price' },
];

const mockData: TestItem[] = [
  { id: '1', name: 'قطعة 1', price: 100 },
  { id: '2', name: 'قطعة 2', price: 200 },
];

describe('ExcelTable Mobile Touch Scrolling', () => {
  const originalMatchMedia = window.matchMedia;

  beforeEach(() => {
    // Default to mobile touch environment (no fine pointer)
    window.matchMedia = vi.fn().mockImplementation(query => ({
      matches: query === '(pointer: fine)' ? false : true,
      media: query,
      onchange: null,
      addListener: vi.fn(),
      removeListener: vi.fn(),
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      dispatchEvent: vi.fn(),
    }));
  });

  afterEach(() => {
    window.matchMedia = originalMatchMedia;
  });

  it('renders table scroll viewport with touch-pan and overscroll-y-auto classes', () => {
    render(
      <ExcelTable
        columns={mockColumns}
        data={mockData}
        title="جدول الاختبار"
      />
    );

    const scrollContainer = screen.getByRole('table').closest('[data-table-scroll="true"]');
    expect(scrollContainer).toBeInTheDocument();
    expect(scrollContainer).toHaveClass('touch-pan-x');
    expect(scrollContainer).toHaveClass('touch-pan-y');
    expect(scrollContainer).toHaveClass('overscroll-y-auto');
    expect(scrollContainer).toHaveClass('overscroll-x-contain');
    expect((scrollContainer as HTMLElement).style.touchAction).toBe('pan-x pan-y');
  });

  it('does NOT set draggable="true" on rows when in mobile/touch environment', () => {
    const handleOrderChange = vi.fn();
    render(
      <ExcelTable
        columns={mockColumns}
        data={mockData}
        onOrderChange={handleOrderChange}
      />
    );

    const rows = screen.getAllByRole('row');
    // First row is header row, subsequent rows are data rows
    const dataRows = rows.slice(1);
    expect(dataRows.length).toBeGreaterThan(0);
    for (const row of dataRows) {
      expect(row.getAttribute('draggable')).toBe('false');
    }
  });

  it('sets draggable="true" on desktop with fine mouse pointer', () => {
    window.matchMedia = vi.fn().mockImplementation(query => ({
      matches: query === '(pointer: fine)' ? true : false,
      media: query,
      onchange: null,
      addListener: vi.fn(),
      removeListener: vi.fn(),
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      dispatchEvent: vi.fn(),
    }));

    const handleOrderChange = vi.fn();
    render(
      <ExcelTable
        columns={mockColumns}
        data={mockData}
        onOrderChange={handleOrderChange}
      />
    );

    const rows = screen.getAllByRole('row');
    const dataRows = rows.slice(1);
    expect(dataRows.length).toBeGreaterThan(0);
    for (const row of dataRows) {
      expect(row.getAttribute('draggable')).toBe('true');
    }
  });

  it('hides resize handles on mobile screens with hidden md:block', () => {
    const onResizeStart = vi.fn();
    const { container } = render(<ExcelTableResizeHandles onResizeStart={onResizeStart} />);

    const handles = container.querySelectorAll('[role="presentation"]');
    expect(handles.length).toBe(8);
    for (const handle of handles) {
      expect(handle).toHaveClass('hidden');
      expect(handle).toHaveClass('md:block');
    }
  });
});
