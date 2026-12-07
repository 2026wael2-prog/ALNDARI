import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import SmartImportView from './SmartImportView';
import { documentAiService } from '../../ai/documentService';
import { useFeedbackStore } from '../../feedback/store';

vi.mock('../../ai/documentService', () => ({
  documentAiService: {
    parseDocuments: vi.fn(),
    parseDocument: vi.fn(),
  },
}));

vi.mock('../../settings/hooks', () => ({
  useCurrencies: () => ({
    currencies: {
      data: [
        { code: 'SAR', name_ar: 'ريال سعودي' },
        { code: 'YER', name_ar: 'ريال يمني' },
      ],
    },
  }),
}));

vi.mock('../../inventory/hooks/useInventoryManagement', () => ({
  useWarehouses: () => ({
    data: [{ id: 'wh-main', name_ar: 'المخزن الرئيسي', is_primary: true }],
  }),
}));

vi.mock('../../inventory/hooks/useProducts', () => ({
  useProducts: () => ({
    data: [
      {
        id: 'prod-1',
        name_ar: 'فحمات فرامل أمامي',
        sku: 'AZ-001',
        part_number: 'BRK-10',
        brand: 'TOYOTA',
        cost_price: 110,
        selling_price: 150,
      },
    ],
  }),
}));

vi.mock('../../parties/hooks', () => ({
  useParties: () => ({
    data: [{ id: 'sup-1', name: 'مورد القطع الذهبي', phone: '771122334' }],
  }),
}));

vi.mock('../../../ui/common/ExcelTable', () => ({
  default: ({ data }: { data: Array<{ name?: string }> }) => (
    <div data-testid="mock-excel-table">{data.map(row => row.name).join(',')}</div>
  ),
}));

describe('SmartImportView', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    useFeedbackStore.setState({ toasts: [] });
  });

  it('extracts invoice items, matches supplier & catalog product, and forwards enriched payload', async () => {
    vi.mocked(documentAiService.parseDocuments).mockResolvedValueOnce({
      result: {
        items: [
          {
            id: 'ai-1',
            name: 'فحمات فرامل',
            brand: 'TOYOTA',
            partNumber: 'BRK-10',
            quantity: 4,
            unitPrice: 120,
            discount: 0,
            lineTotal: 480,
            confidence: 0.96,
            matchStatus: 'new',
          },
        ],
        supplierName: 'مورد القطع الذهبي',
        invoiceNumber: 'SUP-991',
        issueDate: '2026-12-06',
        paymentMethod: 'credit',
        currency: 'SAR',
        grandTotal: 480,
        modelUsed: 'google/gemini-2.5-flash',
        processingMs: 1200,
        mathCheck: {
          linesSum: 480,
          expectedGrandTotal: 480,
          documentGrandTotal: 480,
          difference: 0,
          isBalanced: true,
          discrepantRowCount: 0,
          averageConfidence: 0.96,
        },
        warnings: [],
      },
      assets: [],
    });

    const onConfirm = vi.fn();
    const { container } = render(<SmartImportView mode="invoice" onConfirm={onConfirm} />);

    expect(screen.getByText('الاستيراد الذكي لفاتورة المشتريات')).toBeInTheDocument();

    const fileInput = container.querySelector('input[type="file"]');
    expect(fileInput).not.toBeNull();

    const samplePdf = new File(['%PDF-1.4'], 'invoice.pdf', { type: 'application/pdf' });
    if (fileInput) {
      fireEvent.change(fileInput, { target: { files: [samplePdf] } });
    }

    await waitFor(() => {
      expect(screen.getByTestId('mock-excel-table')).toHaveTextContent('فحمات فرامل');
    });

    fireEvent.click(screen.getByRole('button', { name: /نقل البيانات للفاتورة/i }));

    expect(onConfirm).toHaveBeenCalledTimes(1);
    const payload = onConfirm.mock.calls[0]?.[0];
    expect(payload.supplierId).toBe('sup-1');
    expect(payload.supplierName).toBe('مورد القطع الذهبي');
    expect(payload.invoiceNumber).toBe('SUP-991');
    expect(payload.issueDate).toBe('2026-12-06');
    expect(payload.currency).toBe('SAR');
    expect(payload.warehouseId).toBe('wh-main');
    expect(payload.items[0].matchedProductId).toBe('prod-1');
    expect(payload.items[0].matchStatus).toBe('matched');
    expect(payload.items[0].warehouse_id).toBe('wh-main');
  });

  it('shows error toast and stays on upload step when parser returns empty items', async () => {
    vi.mocked(documentAiService.parseDocuments).mockResolvedValueOnce({
      result: {
        items: [],
        supplierName: '',
        currency: 'SAR',
        modelUsed: 'google/gemini-2.5-flash',
        processingMs: 400,
        mathCheck: {
          linesSum: 0,
          expectedGrandTotal: 0,
          documentGrandTotal: null,
          difference: 0,
          isBalanced: true,
          discrepantRowCount: 0,
          averageConfidence: 0,
        },
        warnings: [],
      },
      assets: [],
    });

    const onConfirm = vi.fn();
    const { container } = render(<SmartImportView mode="inventory" onConfirm={onConfirm} />);
    const fileInput = container.querySelector('input[type="file"]');
    const samplePdf = new File(['%PDF-1.4'], 'empty.pdf', { type: 'application/pdf' });

    if (fileInput) {
      fireEvent.change(fileInput, { target: { files: [samplePdf] } });
    }

    await waitFor(() => {
      const toasts = useFeedbackStore.getState().toasts;
      expect(toasts.some(t => t.type === 'error')).toBe(true);
    });

    expect(onConfirm).not.toHaveBeenCalled();
    expect(screen.getByText('الاستيراد الذكي للأصناف')).toBeInTheDocument();
  });
});
