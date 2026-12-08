import { useEffect, useMemo, useRef, useState } from 'react';
import { useInvoiceDetails, useUpdateInvoice } from '../../hooks';
import { usePurchaseDetails, useUpdatePurchase } from '../../../purchases/hooks';
import { usePaymentAccounts } from '../../../accounting/hooks';
import { useCurrencies } from '../../../settings/hooks';
import { useAuthStore } from '../../../auth/store';
import { useFeedbackStore } from '../../../feedback/store';
import { findBelowCostSaleItem, formatBelowCostError } from '../../utils/salePriceGuard';
import { resolveCashboxForCurrency } from '../../../accounting/utils/currencyCashboxBinding';
import type { ProductSearchResult } from '../../hooks/useProductSearch';

export type EditInvoiceMode = 'sale' | 'purchase';

export interface EditItemRow {
  rowKey: string;
  productId: string;
  name: string;
  sku: string;
  partNumber?: string | undefined;
  quantity: number;
  unitPrice: number;
  discount: number;
  taxRate: number;
  costPrice?: number | undefined;
  warehouseId?: string;
}

interface RawInvoiceLine {
  id?: string;
  product_id?: string;
  productId?: string;
  product?: {
    id?: string;
    name_ar?: string;
    sku?: string;
    part_number?: string;
    cost_price?: number | string | null;
    purchase_price?: number | string | null;
  } | null;
  product_name?: string;
  name?: string;
  sku?: string;
  part_number?: string;
  cost_price?: number | string | null;
  quantity?: number | string;
  unit_price?: number | string;
  unitPrice?: number | string;
  discount_amount?: number | string;
  discount?: number | string;
  tax_amount?: number | string;
  tax_rate?: number | string | null;
  taxRate?: number | string | null;
  warehouse_id?: string;
}

interface RawInvoiceDetail {
  invoice_number?: string;
  status?: string;
  party_id?: string | null;
  party?: { name?: string } | null;
  parties?: { name?: string } | null;
  party_name?: string;
  payment_method?: string;
  payment_account_id?: string;
  issue_date?: string;
  due_date?: string;
  notes?: string;
  currency_code?: string;
  exchange_rate?: number | string;
  total_amount?: number | string;
  total_document_amount?: number | string | null;
  advance_payment?: number | string;
  branch_id?: string;
  invoice_items?: RawInvoiceLine[];
  items?: RawInvoiceLine[];
}

export function useEditInvoiceForm(params: {
  invoiceId: string;
  mode?: EditInvoiceMode;
  isOpen?: boolean;
  onClose: () => void;
  onSuccess?: (() => void) | undefined;
}) {
  const { invoiceId, mode = 'sale', isOpen = true, onClose, onSuccess } = params;
  const isPurchase = mode === 'purchase';
  const { user } = useAuthStore();
  const { showToast } = useFeedbackStore();
  const companyId = user?.company_id || '';
  const hydratedInvoiceIdRef = useRef<string | null>(null);

  const salesQuery = useInvoiceDetails(isPurchase ? null : invoiceId);
  const purchaseQuery = usePurchaseDetails(isPurchase ? invoiceId : null);
  const rawInvoice = isPurchase ? purchaseQuery.data : salesQuery.data;
  const invoiceLoading = isPurchase ? purchaseQuery.isLoading : salesQuery.isLoading;
  const invoiceError = isPurchase ? purchaseQuery.error : salesQuery.error;
  const invoice = rawInvoice as RawInvoiceDetail | undefined;

  const salesUpdate = useUpdateInvoice();
  const purchaseUpdate = useUpdatePurchase();
  const isUpdating = isPurchase ? purchaseUpdate.isPending : salesUpdate.isPending;
  const { data: paymentAccounts } = usePaymentAccounts();
  const { rates } = useCurrencies();

  const [partyId, setPartyId] = useState<string | null>(null);
  const [customerName, setCustomerName] = useState<string>('');
  const [paymentMethod, setPaymentMethod] = useState<'cash' | 'credit'>('cash');
  const [paymentAccountId, setPaymentAccountId] = useState<string>('');
  const [issueDate, setIssueDate] = useState<string>('');
  const [dueDate, setDueDate] = useState<string>('');
  const [notes, setNotes] = useState<string>('');
  const [currencyCode, setCurrencyCode] = useState<string>('SAR');
  const [exchangeRateDisplay, setExchangeRateDisplay] = useState<number>(1);
  const [items, setItems] = useState<EditItemRow[]>([]);
  const [showDiscount, setShowDiscount] = useState<boolean>(false);
  const [showConfirm, setShowConfirm] = useState<boolean>(false);

  const defaultYerRate = useMemo(() => {
    const yerRow = rates.data?.find(
      (r: { currency_code: string; rate_to_base: number }) => r.currency_code === 'YER'
    );
    const raw = Number(yerRow?.rate_to_base || 0);
    if (raw > 0 && raw < 1) return Math.round(1 / raw);
    if (raw > 1) return raw;
    return 425;
  }, [rates.data]);

  useEffect(() => {
    if (!isOpen) {
      hydratedInvoiceIdRef.current = null;
      return;
    }
    if (!invoice || hydratedInvoiceIdRef.current === invoiceId) return;
    hydratedInvoiceIdRef.current = invoiceId;

    setPartyId(invoice.party_id || null);
    setCustomerName(
      invoice.party?.name ||
        invoice.party_name ||
        invoice.parties?.name ||
        (isPurchase ? 'مورد عام' : 'عميل نقدي')
    );
    setPaymentMethod(invoice.payment_method === 'credit' ? 'credit' : 'cash');
    setPaymentAccountId(invoice.payment_account_id || '');
    setIssueDate(invoice.issue_date || '');
    setDueDate(invoice.due_date || '');
    setNotes(invoice.notes || '');

    const initCurr = String(invoice.currency_code || 'SAR').toUpperCase();
    setCurrencyCode(initCurr);
    const rawRate = Number(invoice.exchange_rate || 1);
    if (initCurr === 'YER') {
      setExchangeRateDisplay(
        rawRate > 0 && rawRate < 1
          ? Math.round(1 / rawRate)
          : rawRate > 1
            ? rawRate
            : defaultYerRate
      );
    } else {
      setExchangeRateDisplay(rawRate > 0 ? rawRate : 1);
    }

    const rawItems = invoice.invoice_items || invoice.items || [];
    const initialItems: EditItemRow[] = rawItems.map((ii, idx) => {
      const qty = Number(ii.quantity || 1);
      const price = Number(ii.unit_price || ii.unitPrice || 0);
      const disc = Number(ii.discount_amount || ii.discount || 0);
      const lineNet = Math.max(0, qty * price - disc);
      const taxAmt = Number(ii.tax_amount || 0);
      const derivedTaxRate =
        ii.tax_rate != null
          ? Number(ii.tax_rate)
          : ii.taxRate != null
            ? Number(ii.taxRate)
            : taxAmt > 0 && lineNet > 0
              ? Math.round((taxAmt / lineNet) * 100 * 100) / 100
              : 0;
      const partNum = ii.product?.part_number || ii.part_number;
      const itemCostPrice = Number(ii.product?.cost_price || ii.product?.purchase_price || ii.cost_price || 0);
      return {
        rowKey: ii.id || `init-${idx}-${ii.product_id || ii.productId || 'row'}`,
        productId: ii.product_id || ii.product?.id || ii.productId || '',
        name: ii.product?.name_ar || ii.product_name || ii.name || 'صنف',
        sku: ii.product?.sku || ii.sku || '',
        ...(partNum ? { partNumber: partNum } : {}),
        quantity: qty,
        unitPrice: price,
        discount: disc,
        taxRate: derivedTaxRate,
        ...(itemCostPrice > 0 ? { costPrice: itemCostPrice } : {}),
        ...(ii.warehouse_id ? { warehouseId: ii.warehouse_id } : {}),
      };
    });
    setItems(initialItems);
    setShowDiscount(initialItems.some(i => i.discount > 0));
  }, [invoice, invoiceId, isOpen, defaultYerRate]);

  const validItems = useMemo(() => items.filter(i => Boolean(i.productId)), [items]);

  const summary = useMemo(() => {
    let subtotal = 0;
    let discount = 0;
    let tax = 0;

    validItems.forEach(item => {
      const effectiveDisc = showDiscount ? item.discount : 0;
      const lineNet = Math.max(0, item.quantity * item.unitPrice - effectiveDisc);
      const lineTax = (lineNet * item.taxRate) / 100;
      subtotal += item.quantity * item.unitPrice;
      discount += effectiveDisc;
      tax += lineTax;
    });

    const total = Math.max(0, subtotal - discount + tax);
    return {
      subtotal: Math.round(subtotal * 100) / 100,
      discount: Math.round(discount * 100) / 100,
      tax: Math.round(tax * 100) / 100,
      total: Math.round(total * 100) / 100,
    };
  }, [validItems, showDiscount]);

  const originalCurrency = String(invoice?.currency_code || 'SAR').toUpperCase();
  const isCurrencyChanged = currencyCode !== originalCurrency;
  const oldTotal = Number(invoice?.total_amount || 0);
  const oldDocumentTotal =
    invoice?.total_document_amount != null && Number(invoice.total_document_amount) > 0
      ? Number(invoice.total_document_amount)
      : oldTotal;
  const difference = isCurrencyChanged ? 0 : summary.total - oldDocumentTotal;

  const handleCurrencyChange = (nextCurrency: 'SAR' | 'YER') => {
    if (nextCurrency === currencyCode) return;
    const rate = exchangeRateDisplay > 1 ? exchangeRateDisplay : defaultYerRate;

    if (currencyCode === 'YER' && nextCurrency === 'SAR') {
      setItems(prev =>
        prev.map(item => ({
          ...item,
          unitPrice: Math.round((item.unitPrice / rate) * 100) / 100,
          discount: Math.round((item.discount / rate) * 100) / 100,
        }))
      );
      setCurrencyCode('SAR');
      setExchangeRateDisplay(1);
    } else if (currencyCode === 'SAR' && nextCurrency === 'YER') {
      setItems(prev =>
        prev.map(item => ({
          ...item,
          unitPrice: Math.round(item.unitPrice * rate),
          discount: Math.round(item.discount * rate),
        }))
      );
      setCurrencyCode('YER');
      setExchangeRateDisplay(rate);
    }

    // مزامنة حساب الصندوق/الخزينة تلقائياً مع العملة الجديدة لمنع خطأ تعارض عملة الصندوق
    const matchingBox = resolveCashboxForCurrency(paymentAccounts, nextCurrency);
    setPaymentAccountId(matchingBox?.id || '');
  };

  const handleQuantityChange = (index: number, newQty: number) => {
    if (newQty < 0) return;
    setItems(prev =>
      prev.map((item, i) => (i === index ? { ...item, quantity: newQty } : item))
    );
  };

  const handleUnitPriceChange = (index: number, newPrice: number) => {
    if (newPrice < 0) return;
    setItems(prev =>
      prev.map((item, i) => (i === index ? { ...item, unitPrice: newPrice } : item))
    );
  };

  const handleDiscountChange = (index: number, newDiscount: number) => {
    if (newDiscount < 0) return;
    setItems(prev =>
      prev.map((item, i) => (i === index ? { ...item, discount: newDiscount } : item))
    );
  };

  const handleRemoveItem = (index: number) => {
    const remainingValid = items.filter((item, i) => i !== index && Boolean(item.productId));
    if (remainingValid.length === 0 && items.length <= 1) {
      showToast('يجب أن تحتوي الفاتورة على صنف واحد على الأقل.', 'error');
      return;
    }
    setItems(prev => prev.filter((_, i) => i !== index));
  };

  const handleAddEmptyRow = (): number => {
    const nextIdx = items.length;
    setItems(prev => [
      ...prev,
      {
        rowKey: `row-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
        productId: '',
        name: '',
        sku: '',
        quantity: 1,
        unitPrice: 0,
        discount: 0,
        taxRate: 0,
      },
    ]);
    return nextIdx;
  };

  const handleReplaceItemProduct = (
    index: number,
    product: {
      id: string;
      name_ar?: string | null;
      name?: string | null;
      sku?: string | null;
      part_number?: string | null;
      sale_price?: number | string | null;
      cost_price?: number | string | null;
      purchase_price?: number | string | null;
    }
  ) => {
    const baseUnitPrice = isPurchase
      ? Number(product.cost_price || product.purchase_price || product.sale_price || 0)
      : Number(product.sale_price || 0);
    const effectiveRate = exchangeRateDisplay > 1 ? exchangeRateDisplay : defaultYerRate;
    const convertedPrice =
      currencyCode === 'YER' ? Math.round(baseUnitPrice * effectiveRate) : baseUnitPrice;
    const partNum = product.part_number || undefined;
    const prodName = product.name_ar || product.name || 'صنف';
    const itemCostPrice = Number(product.cost_price || product.purchase_price || 0);

    setItems(prev => {
      if (index < 0 || index >= prev.length) {
        return [
          ...prev,
          {
            rowKey: `row-${Date.now()}-${product.id}`,
            productId: product.id,
            name: prodName,
            sku: product.sku || '',
            ...(partNum ? { partNumber: partNum } : {}),
            quantity: 1,
            unitPrice: convertedPrice,
            discount: 0,
            taxRate: 0,
            ...(itemCostPrice > 0 ? { costPrice: itemCostPrice } : {}),
          },
        ];
      }
      return prev.map((row, i) =>
        i === index
          ? {
              ...row,
              productId: product.id,
              name: prodName,
              sku: product.sku || '',
              ...(partNum ? { partNumber: partNum } : {}),
              quantity: row.quantity > 0 ? row.quantity : 1,
              unitPrice: convertedPrice,
              discount: 0,
              costPrice: itemCostPrice > 0 ? itemCostPrice : undefined,
            }
          : row
      );
    });
  };

  const handleLineTotalChange = (index: number, newTotal: number) => {
    if (newTotal < 0) return;
    setItems(prev =>
      prev.map((item, i) => {
        if (i !== index) return item;
        const discount = showDiscount ? item.discount : 0;
        if (item.quantity <= 0) {
          return { ...item, quantity: 1, unitPrice: Math.max(0, newTotal + discount) };
        }
        const newPrice = Math.max(0, (newTotal + discount) / item.quantity);
        return { ...item, unitPrice: Number(newPrice.toFixed(4)) };
      })
    );
  };

  const handleAddProduct = (product: ProductSearchResult) => {
    const existingIndex = items.findIndex(i => i.productId === product.id);
    if (existingIndex >= 0) {
      handleQuantityChange(existingIndex, items[existingIndex].quantity + 1);
    } else {
      const emptyIndex = items.findIndex(i => !i.productId);
      if (emptyIndex >= 0) {
        handleReplaceItemProduct(emptyIndex, product);
        return;
      }
      const prodAny = product as ProductSearchResult & {
        cost_price?: number | string | null;
        purchase_price?: number | string | null;
      };
      const baseUnitPrice = isPurchase
        ? Number(prodAny.cost_price || prodAny.purchase_price || prodAny.sale_price || 0)
        : Number(prodAny.sale_price || 0);
      const effectiveRate = exchangeRateDisplay > 1 ? exchangeRateDisplay : defaultYerRate;
      const convertedPrice =
        currencyCode === 'YER' ? Math.round(baseUnitPrice * effectiveRate) : baseUnitPrice;
      setItems(prev => [
        ...prev,
        {
          rowKey: `row-${Date.now()}-${product.id}`,
          productId: product.id,
          name: product.name_ar,
          sku: product.sku || '',
          ...(product.part_number ? { partNumber: product.part_number } : {}),
          quantity: 1,
          unitPrice: convertedPrice,
          discount: 0,
          taxRate: 0,
        },
      ]);
    }
  };

  const isHighImpactChange =
    isCurrencyChanged ||
    (invoice?.party_id || null) !== (partyId || null) ||
    (invoice?.payment_method === 'credit' ? 'credit' : 'cash') !== paymentMethod;

  const handleSave = () => {
    if (validItems.length === 0) {
      showToast('لا يمكن حفظ فاتورة بدون أصناف.', 'error');
      return;
    }
    if (validItems.some(i => !i.quantity || i.quantity <= 0)) {
      showToast('يجب أن تكون كمية كل صنف أكبر من صفر.', 'error');
      return;
    }
    if (!isPurchase) {
      const effectiveRate =
        currencyCode === 'SAR'
          ? 1
          : exchangeRateDisplay > 1
            ? exchangeRateDisplay
            : defaultYerRate;
      const belowCostViolation = findBelowCostSaleItem(
        validItems.map(i => ({
          name: i.name,
          quantity: i.quantity,
          unitPrice: i.unitPrice,
          discountAmount: showDiscount ? i.discount : 0,
          costPrice: i.costPrice,
        })),
        currencyCode,
        effectiveRate
      );
      if (belowCostViolation) {
        showToast(formatBelowCostError(belowCostViolation), 'error');
        return;
      }
    }
    if (paymentMethod === 'credit' && !partyId) {
      showToast(
        isPurchase ? 'يجب تحديد المورد لفاتورة المشتريات الآجلة.' : 'يجب تحديد العميل للفاتورة الآجلة.',
        'error'
      );
      return;
    }
    if (isHighImpactChange) {
      setShowConfirm(true);
    } else {
      executeSave();
    }
  };

  const executeSave = () => {
    const payload = {
      invoiceId,
      partyId: partyId || null,
      items: validItems.map(i => ({
        productId: i.productId,
        quantity: i.quantity,
        unitPrice: i.unitPrice,
        discount: showDiscount ? i.discount : 0,
        taxRate: i.taxRate,
        ...(i.warehouseId ? { warehouseId: i.warehouseId } : {}),
      })),
      paymentMethod,
      treasuryAccountId: paymentAccountId || undefined,
      issueDate: issueDate || undefined,
      dueDate: dueDate || undefined,
      notes: notes.trim() || undefined,
      currency: currencyCode,
      exchangeRate:
        currencyCode === 'SAR'
          ? 1
          : exchangeRateDisplay > 1
            ? exchangeRateDisplay
            : defaultYerRate,
      paidAmount:
        paymentMethod === 'credit'
          ? !isCurrencyChanged &&
            invoice?.payment_method === 'credit' &&
            Number(invoice?.advance_payment || 0) > 0
            ? Math.round(
                (Number(invoice.advance_payment) / (Number(invoice?.exchange_rate) || 1)) * 100
              ) / 100
            : 0
          : summary.total,
      branchId: invoice?.branch_id || undefined,
    };

    const callbacks = {
      onSuccess: () => {
        hydratedInvoiceIdRef.current = null;
        setShowConfirm(false);
        onClose();
        onSuccess?.();
      },
      onError: () => {
        setShowConfirm(false);
      },
    };

    if (isPurchase) {
      purchaseUpdate.mutate(payload, callbacks);
    } else {
      salesUpdate.mutate(payload, callbacks);
    }
  };

  const effectiveYerRate = exchangeRateDisplay > 1 ? exchangeRateDisplay : defaultYerRate;

  return {
    companyId,
    invoice,
    invoiceLoading,
    invoiceError,
    isUpdating,
    paymentAccounts: paymentAccounts || [],
    partyId,
    setPartyId,
    customerName,
    setCustomerName,
    paymentMethod,
    setPaymentMethod,
    paymentAccountId,
    setPaymentAccountId,
    issueDate,
    setIssueDate,
    notes,
    setNotes,
    currencyCode,
    exchangeRateDisplay,
    effectiveYerRate,
    setExchangeRateDisplay,
    items,
    validItemsCount: validItems.length,
    showDiscount,
    setShowDiscount,
    summary,
    originalCurrency,
    isCurrencyChanged,
    oldDocumentTotal,
    difference,
    showConfirm,
    setShowConfirm,
    handleCurrencyChange,
    handleQuantityChange,
    handleUnitPriceChange,
    handleDiscountChange,
    handleLineTotalChange,
    handleRemoveItem,
    handleAddProduct,
    handleAddEmptyRow,
    handleReplaceItemProduct,
    handleSave,
    executeSave,
  };
}
