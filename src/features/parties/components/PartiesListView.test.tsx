import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import PartiesListView from './PartiesListView';
import type { Party } from '../types';
import type { Column } from '../../../ui/common/ExcelTable';

vi.mock('../../../lib/hooks/useTranslation', () => ({
  useTranslation: () => ({
    t: (key: string) => key,
    lang: 'ar',
    dir: 'rtl',
  }),
}));

vi.mock('../../entity-inspector', () => ({
  EntityInfoDot: () => null,
}));

vi.mock('../../../ui/common/ExcelTable', () => ({
  default: ({ data }: { data: Party[] }) => (
    <div data-testid="mock-excel-table" data-count={data.length} />
  ),
}));

const makeParties = (count: number): Party[] =>
  Array.from({ length: count }).map((_, idx) => ({
    id: `party-${idx + 1}`,
    company_id: 'comp-1',
    name: `عميل رقم ${String(idx + 1).padStart(2, '0')}`,
    type: 'customer',
    status: 'active',
    phone: `771000${String(idx + 100)}`,
    is_collectible: true,
    balance: 100 + idx,
    balances_by_currency: [{ currency: 'SAR', balance: 100 + idx }],
  })) as Party[];

const columns: Array<Column<Party>> = [
  {
    header: 'الاسم',
    accessor: row => row.name,
    accessorKey: 'name',
  },
];

describe('PartiesListView & PartiesCardsView', () => {
  beforeEach(() => {
    window.localStorage.clear();
  });

  it('defaults to table view, switches to 3-column cards view, and persists preference', () => {
    const parties = makeParties(3);
    render(
      <PartiesListView
        partyType="customer"
        parties={parties}
        isLoading={false}
        columns={columns}
        onEdit={vi.fn()}
      />
    );

    expect(screen.getByTestId('mock-excel-table')).toBeTruthy();
    expect(screen.queryByTestId('parties-cards-grid')).toBeNull();

    const cardsBtn = screen.getByRole('button', { name: 'بطائق' });
    fireEvent.click(cardsBtn);

    const grid = screen.getByTestId('parties-cards-grid');
    expect(grid.className).toContain('lg:grid-cols-3');
    expect(window.localStorage.getItem('alndari:parties:display-mode:customer')).toBe('cards');
    expect(screen.getByTestId('party-card-party-1')).toBeTruthy();
  });

  it('opens SAR currency statement when clicking the SAR balance tile on a card', () => {
    window.localStorage.setItem('alndari:parties:display-mode:customer', 'cards');
    const onViewStatement = vi.fn();
    const parties = makeParties(1);

    render(
      <PartiesListView
        partyType="customer"
        parties={parties}
        isLoading={false}
        columns={columns}
        onEdit={vi.fn()}
        onViewStatement={onViewStatement}
      />
    );

    const sarTile = screen.getByTitle('عرض كشف حساب عميل رقم 01 بعملة SAR');
    fireEvent.click(sarTile);
    expect(onViewStatement).toHaveBeenCalledWith(parties[0], 'SAR');
  });

  it('paginates cards by 24 items per page and navigates cleanly to page 2', () => {
    window.localStorage.setItem('alndari:parties:display-mode:customer', 'cards');
    const parties = makeParties(30);

    render(
      <PartiesListView
        partyType="customer"
        parties={parties}
        isLoading={false}
        columns={columns}
        onEdit={vi.fn()}
      />
    );

    const grid = screen.getByTestId('parties-cards-grid');
    expect(grid.children.length).toBe(24);
    expect(screen.getByTestId('party-card-party-24')).toBeTruthy();
    expect(screen.queryByTestId('party-card-party-25')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'التالي' }));

    expect(screen.getByTestId('parties-cards-grid').children.length).toBe(6);
    expect(screen.getByTestId('party-card-party-25')).toBeTruthy();
    expect(screen.getByTestId('party-card-party-30')).toBeTruthy();
  });
});
