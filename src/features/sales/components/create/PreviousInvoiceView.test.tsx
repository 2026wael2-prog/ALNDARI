import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { PreviousInvoiceView } from './PreviousInvoiceView';

const mockUseInvoiceDetails = vi.fn();
const mockLoadCartState = vi.fn();
const mockShowToast = vi.fn();
const mockRefetch = vi.fn();

vi.mock('../../hooks/index', () => ({
  useInvoiceDetails: (id: string) => mockUseInvoiceDetails(id),
}));

vi.mock('@/features/settings/hooks', () => ({
  useCompany: () => ({ data: { id: 'comp-1', name_ar: 'النظاري' } }),
}));

vi.mock('react-to-print', () => ({
  useReactToPrint: () => vi.fn(),
}));

vi.mock('../../store', () => ({
  useSalesStore: () => ({
    loadCartState: mockLoadCartState,
  }),
}));

vi.mock('@/features/feedback/store', () => ({
  useFeedbackStore: () => ({
    showToast: mockShowToast,
  }),
}));

vi.mock('../PrintableInvoice', () => ({
  default: () => <div data-testid="mock-printable-invoice" />,
}));

vi.mock('./PreviousInvoiceInlineEditor', () => ({
  PreviousInvoiceInlineEditor: ({
    invoiceId,
    onCancel,
  }: {
    invoiceId: string;
    onCancel: () => void;
  }) => (
    <div data-testid="previous-invoice-edit-banner" data-invoice-id={invoiceId}>
      <button type="button" onClick={onCancel}>
        إلغاء التعديل
      </button>
    </div>
  ),
}));

const makeInvoice = (status = 'posted', type = 'sale') => ({
  id: 'inv-100',
  invoice_number: 'INV-100',
  issue_date: '2026-11-29',
  type,
  status,
  payment_method: 'cash',
  currency_code: 'SAR',
  exchange_rate: 1,
  total_amount: 250,
  notes: 'ملاحظة اختبارية',
  parties: { id: 'party-1', name: 'عميل تجربة', phone: '771234567' },
  invoice_items: [
    {
      id: 'line-item-uuid-1',
      product_id: 'real-product-uuid-999',
      description: 'فحمات فرامل',
      quantity: 2,
      unit_price: 125,
      total: 250,
      returned_at: null,
      product: {
        id: 'real-product-uuid-999',
        name_ar: 'فحمات فرامل',
        sku: 'SKU-999',
        cost_price: 80,
        part_number: 'PN-999',
        brand: 'TOY',
      },
    },
  ],
});

describe('PreviousInvoiceView inline editing & copy mapping', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('shows edit button for posted sale invoices, switches into inline editor, and returns on cancel', () => {
    mockUseInvoiceDetails.mockReturnValue({
      data: makeInvoice('posted', 'sale'),
      isLoading: false,
      error: null,
      refetch: mockRefetch,
    });

    render(<PreviousInvoiceView invoiceId="inv-100" onClose={vi.fn()} />);

    const editBtn = screen.getByTestId('previous-invoice-edit-btn');
    expect(editBtn).toBeTruthy();

    fireEvent.click(editBtn);

    const banner = screen.getByTestId('previous-invoice-edit-banner');
    expect(banner.getAttribute('data-invoice-id')).toBe('inv-100');

    fireEvent.click(screen.getByRole('button', { name: 'إلغاء التعديل' }));
    expect(screen.queryByTestId('previous-invoice-edit-banner')).toBeNull();
    expect(screen.getByTestId('previous-invoice-edit-btn')).toBeTruthy();
  });

  it('hides edit button for voided invoices', () => {
    mockUseInvoiceDetails.mockReturnValue({
      data: makeInvoice('void', 'sale'),
      isLoading: false,
      error: null,
      refetch: mockRefetch,
    });

    render(<PreviousInvoiceView invoiceId="inv-100" onClose={vi.fn()} />);
    expect(screen.queryByTestId('previous-invoice-edit-btn')).toBeNull();
  });

  it('copies product_id instead of invoice_items.id when copying previous invoice into a new cart', () => {
    mockUseInvoiceDetails.mockReturnValue({
      data: makeInvoice('paid', 'sale'),
      isLoading: false,
      error: null,
      refetch: mockRefetch,
    });

    const onCopied = vi.fn();
    render(
      <PreviousInvoiceView invoiceId="inv-100" onClose={vi.fn()} onCopiedToNewInvoice={onCopied} />
    );

    fireEvent.click(screen.getByRole('button', { name: /نسخ إلى فاتورة جديدة/ }));

    expect(mockLoadCartState).toHaveBeenCalledTimes(1);
    const payload = mockLoadCartState.mock.calls[0][0] as {
      items: Array<{ productId: string }>;
    };
    expect(payload.items[0].productId).toBe('real-product-uuid-999');
    expect(payload.items[0].productId).not.toBe('line-item-uuid-1');
    expect(onCopied).toHaveBeenCalledTimes(1);
  });
});
