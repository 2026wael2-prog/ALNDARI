import React, { useState, useRef, useEffect, useMemo, useCallback, lazy, Suspense } from 'react';
import {
  Sparkles,
  X,
  ArrowRight,
  RefreshCw,
  Warehouse,
  DollarSign,
  User,
  CheckCircle2,
  AlertTriangle,
  Plus,
  Eye,
  EyeOff,
  ShieldCheck,
  Hash,
  Calendar,
  Link2,
  Sparkle,
  Search,
} from 'lucide-react';
import type { Product } from '../../inventory/types';

const ProductSelectionModal = lazy(
  () => import('../../sales/components/create/ProductSelectionModal')
);
import Button from '../../../ui/base/Button';
import { documentAiService } from '../../ai/documentService';
import ExcelTable from '../../../ui/common/ExcelTable';
import { InlineDateInput } from '../../../ui/common/InlineDateInput';
import { useFeedbackStore } from '../../feedback/store';
import { useAuthStore } from '../../auth/store';
import { useCurrencies } from '../../settings/hooks';
import { useWarehouses } from '../../inventory/hooks/useInventoryManagement';
import { useProducts } from '../../inventory/hooks/useProducts';
import { useParties } from '../../parties/hooks';
import { formatLocalDate } from '../../../core/utils/dateUtils';
import { verifyExtractedInvoiceMath } from '../services/invoiceMathVerifier';
import {
  matchExtractedItemsOnServer,
  matchSupplierFromCatalog,
  type CatalogProductLite,
  type CatalogSupplierLite,
} from '../services/smartImportMatcher';
import { SmartImportUploadZone } from './SmartImportUploadZone';
import { InvoicePreviewPane } from './InvoicePreviewPane';
import type {
  ExtractedInvoiceItem,
  ExtractionQualityMode,
  ImportProgressStage,
  PreparedDocumentAsset,
} from '../types';

export type ExtractedItem = Partial<ExtractedInvoiceItem> & {
  name?: string;
  brand?: string;
  partNumber?: string;
  quantity?: number;
  stock_quantity?: number;
  unitPrice?: number;
  cost_price?: number;
  warehouse_id?: string;
  [key: string]: unknown;
};

export interface SmartImportConfirmPayload {
  items: ExtractedItem[];
  supplierId?: string;
  supplierName?: string;
  invoiceNumber?: string;
  issueDate?: string;
  paymentMethod?: 'cash' | 'credit';
  currency?: string;
  warehouseId?: string;
}

interface Props {
  mode: 'invoice' | 'inventory';
  onConfirm: (data: SmartImportConfirmPayload) => void;
}

const SmartImportView: React.FC<Props> = ({ mode, onConfirm }) => {
  const { showToast } = useFeedbackStore();
  const { user } = useAuthStore();
  const { currencies } = useCurrencies();
  const { data: warehouses } = useWarehouses();
  const { data: rawProducts } = useProducts();
  const { data: rawSuppliers } = useParties('supplier', '', { allBranches: true });

  const fileInputRef = useRef<HTMLInputElement>(null);
  const [step, setStep] = useState<'upload' | 'review'>('upload');
  const [isProcessing, setIsProcessing] = useState(false);
  const [progressStage, setProgressStage] = useState<ImportProgressStage>('idle');
  const [qualityMode, setQualityMode] = useState<ExtractionQualityMode>('fast');

  const [preparedAssets, setPreparedAssets] = useState<PreparedDocumentAsset[]>([]);
  const [showPreview, setShowPreview] = useState(true);

  const [extractedItems, setExtractedItems] = useState<ExtractedInvoiceItem[]>([]);
  const [detectedSupplier, setDetectedSupplier] = useState<string>('');
  const [selectedSupplierId, setSelectedSupplierId] = useState<string>('');
  const [detectedInvoiceNumber, setDetectedInvoiceNumber] = useState<string>('');
  const [detectedIssueDate, setDetectedIssueDate] = useState<string>(() => formatLocalDate());
  const [detectedPaymentMethod, setDetectedPaymentMethod] = useState<'cash' | 'credit'>('credit');
  const [detectedCurrency, setDetectedCurrency] = useState<string>('SAR');
  const [selectedWarehouseId, setSelectedWarehouseId] = useState<string>('');
  const [documentGrandTotal, setDocumentGrandTotal] = useState<number | null>(null);
  const [invoiceDiscount, setInvoiceDiscount] = useState<number>(0);
  const [invoiceTax, setInvoiceTax] = useState<number>(0);
  const [modelUsed, setModelUsed] = useState<string>('');
  const [processingMs, setProcessingMs] = useState<number>(0);
  const [explorerRowIndex, setExplorerRowIndex] = useState<number | null>(null);

  const catalogProducts = useMemo(
    () => (Array.isArray(rawProducts) ? (rawProducts as unknown as CatalogProductLite[]) : []),
    [rawProducts]
  );
  const catalogSuppliers = useMemo(
    () => (Array.isArray(rawSuppliers) ? (rawSuppliers as unknown as CatalogSupplierLite[]) : []),
    [rawSuppliers]
  );

  useEffect(() => {
    if (warehouses && warehouses.length > 0 && !selectedWarehouseId) {
      const whArray = warehouses as Array<{ id: string; is_primary?: boolean }>;
      const primary = whArray.find(w => w.is_primary) ?? whArray[0];
      if (primary?.id) setSelectedWarehouseId(primary.id);
    }
  }, [warehouses, selectedWarehouseId]);

  const runExtraction = useCallback(
    async (
      files: File[],
      targetQuality: ExtractionQualityMode,
      reuseAssets?: PreparedDocumentAsset[]
    ) => {
      setIsProcessing(true);
      setProgressStage('preprocessing');
      try {
        const { result, assets } = await documentAiService.parseDocuments(files, mode, {
          qualityMode: targetQuality,
          onProgress: setProgressStage,
          ...(reuseAssets ? { preparedAssets: reuseAssets } : {}),
        });

        if (!result.items || result.items.length === 0) {
          throw new Error('لم يتم العثور على أصناف في المستند. تأكد من وضوح الصورة أو جرّب وضع الدقة القصوى.');
        }

        setProgressStage('matching');
        const matchedItems = await matchExtractedItemsOnServer(
          user?.company_id,
          result.items,
          catalogProducts,
          25
        );
        const supMatch = matchSupplierFromCatalog(
          result.supplierName,
          result.supplierPhone,
          catalogSuppliers
        );

        setPreparedAssets(assets);
        setExtractedItems(matchedItems);
        setDetectedSupplier(supMatch.best?.name ?? result.supplierName ?? '');
        setSelectedSupplierId(supMatch.best?.id ?? '');
        setDetectedInvoiceNumber(result.invoiceNumber ?? '');
        setDetectedIssueDate(result.issueDate ?? formatLocalDate());
        setDetectedPaymentMethod(result.paymentMethod ?? 'credit');
        setDetectedCurrency((result.currency || 'SAR').toUpperCase());
        setDocumentGrandTotal(result.grandTotal ?? null);
        setInvoiceDiscount(result.discount ?? 0);
        setInvoiceTax(result.tax ?? 0);
        setModelUsed(result.modelUsed);
        setProcessingMs(result.processingMs);
        setProgressStage('done');
        setStep('review');

        const matchedCount = matchedItems.filter(i => i.matchStatus === 'matched').length;
        showToast(
          `تم استخراج ${matchedItems.length} صنف (${matchedCount} مطابق تلقائياً) في ${(result.processingMs / 1000).toFixed(1)} ث`,
          'success'
        );
      } catch (err) {
        showToast(err instanceof Error ? err.message : 'تعذر تحليل المستند', 'error');
      } finally {
        setIsProcessing(false);
        setProgressStage('idle');
      }
    },
    [catalogProducts, catalogSuppliers, mode, showToast, user?.company_id]
  );

  const liveMath = useMemo(
    () =>
      verifyExtractedInvoiceMath(extractedItems, {
        documentGrandTotal,
        invoiceDiscount,
        invoiceTax,
      }),
    [extractedItems, documentGrandTotal, invoiceDiscount, invoiceTax]
  );

  const matchStats = useMemo(() => {
    let matched = 0;
    let suggested = 0;
    let created = 0;
    for (const item of extractedItems) {
      if (item.matchStatus === 'matched') matched += 1;
      else if (item.matchStatus === 'suggested') suggested += 1;
      else created += 1;
    }
    return { matched, suggested, created };
  }, [extractedItems]);

  const handleToggleItemMatch = (rowIndex: number) => {
    setExtractedItems(prev => {
      const next = [...prev];
      const item = next[rowIndex];
      if (!item) return prev;

      if (item.matchStatus === 'suggested' && item.matchedProductId) {
        const top = item.candidates?.[0];
        const nextPrice = item.unitPrice > 0 ? item.unitPrice : (top?.costPrice ?? 0);
        next[rowIndex] = {
          ...item,
          matchStatus: 'matched',
          name: top?.name || item.matchedProductName || item.name,
          partNumber: top?.partNumber || item.partNumber,
          brand: top?.brand || item.brand,
          unitPrice: nextPrice,
          cost_price: nextPrice,
        };
      } else if (item.matchStatus === 'matched') {
        const updated: ExtractedInvoiceItem = { ...item, matchStatus: 'new' };
        delete updated.matchedProductId;
        delete updated.matchedProductName;
        delete updated.matchedSku;
        next[rowIndex] = updated;
      } else if (item.candidates && item.candidates[0]) {
        const top = item.candidates[0];
        const nextPrice = item.unitPrice > 0 ? item.unitPrice : top.costPrice || 0;
        next[rowIndex] = {
          ...item,
          matchStatus: 'matched',
          matchedProductId: top.id,
          matchedProductName: top.name,
          matchedSku: top.sku,
          name: top.name || item.name,
          partNumber: top.partNumber || item.partNumber,
          brand: top.brand || item.brand,
          unitPrice: nextPrice,
          cost_price: nextPrice,
        };
      } else {
        setExplorerRowIndex(rowIndex);
      }
      return next;
    });
  };

  const handleSelectProductFromExplorer = useCallback((product: Product) => {
    setExtractedItems(prev => {
      if (explorerRowIndex === null || explorerRowIndex < 0 || explorerRowIndex >= prev.length) {
        return prev;
      }
      const next = [...prev];
      const row = next[explorerRowIndex];
      if (!row) return prev;

      const catalogName = (product.name_ar || product.name || row.name).trim();
      const catalogCost = Number(product.cost_price || product.purchase_price || 0) || 0;
      const effectivePrice = row.unitPrice > 0 ? row.unitPrice : catalogCost;
      const effectiveTotal =
        Math.round(Math.max(0, (row.quantity || 1) * effectivePrice - (row.discount || 0)) * 100) /
        100;

      next[explorerRowIndex] = {
        ...row,
        matchStatus: 'matched',
        matchedProductId: product.id,
        matchedProductName: catalogName,
        matchedSku: product.sku || '',
        name: catalogName,
        partNumber: product.part_number || row.partNumber,
        brand: product.brand || row.brand,
        unitPrice: effectivePrice,
        cost_price: effectivePrice,
        lineTotal: effectiveTotal,
        catalogCostPrice: catalogCost,
      };
      return next;
    });
    setExplorerRowIndex(null);
  }, [explorerRowIndex]);

  const handleAddEmptyRow = () => {
    setExtractedItems(prev => [
      ...prev,
      {
        id: `manual-${Date.now()}`,
        name: '',
        brand: '',
        partNumber: '',
        quantity: 1,
        stock_quantity: 1,
        unitPrice: 0,
        cost_price: 0,
        discount: 0,
        lineTotal: 0,
        confidence: 1,
        matchStatus: 'new',
      },
    ]);
  };

  const [isConfirming, setIsConfirming] = useState(false);

  const handleConfirm = async () => {
    if (isConfirming) return;
    const valid = extractedItems.filter(i => i.name.trim() !== '' || i.partNumber.trim() !== '');
    if (valid.length === 0) {
      showToast('أضف صنفاً واحداً على الأقل قبل النقل', 'warning');
      return;
    }
    setIsConfirming(true);
    try {
      await Promise.resolve(
        onConfirm({
          items: valid.map(item => ({
            ...item,
            warehouse_id: selectedWarehouseId,
          })),
          ...(selectedSupplierId ? { supplierId: selectedSupplierId } : {}),
          supplierName: detectedSupplier,
          ...(detectedInvoiceNumber ? { invoiceNumber: detectedInvoiceNumber } : {}),
          ...(detectedIssueDate ? { issueDate: detectedIssueDate } : {}),
          paymentMethod: detectedPaymentMethod,
          currency: detectedCurrency,
          warehouseId: selectedWarehouseId,
        })
      );
    } finally {
      setIsConfirming(false);
    }
  };

  const currencyList = Array.isArray(currencies.data)
    ? (currencies.data as Array<{ code: string }>)
    : [{ code: 'SAR' }, { code: 'YER' }];

  const columns = useMemo(
    () => [
      {
        header: 'المطابقة',
        width: '122px',
        accessor: (row: ExtractedInvoiceItem, idx?: number) => {
          const rowIndex = typeof idx === 'number' ? idx : extractedItems.indexOf(row);
          const explorerBtn = (
            <button
              type="button"
              onClick={e => {
                e.stopPropagation();
                setExplorerRowIndex(rowIndex);
              }}
              title="بحث ومطابقة من مستكشف الأصناف الذكي"
              className="inline-flex h-5 w-5 items-center justify-center rounded-md border border-slate-200 bg-white text-slate-600 transition hover:border-blue-400 hover:bg-blue-50 hover:text-blue-700 dark:border-slate-700 dark:bg-slate-800 dark:text-slate-300 dark:hover:border-blue-500 dark:hover:text-blue-300"
            >
              <Search size={11} />
            </button>
          );

          if (row.matchStatus === 'matched') {
            return (
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => handleToggleItemMatch(rowIndex)}
                  title={`مربوط بصنف: ${row.matchedProductName ?? ''} — انقر لفك الربط`}
                  className="inline-flex items-center gap-1 rounded-full bg-emerald-100 px-2 py-0.5 text-[10px] font-black text-emerald-700 hover:bg-emerald-200 dark:bg-emerald-950/50 dark:text-emerald-300"
                >
                  <Link2 size={10} /> مطابق
                </button>
                {explorerBtn}
              </div>
            );
          }
          if (row.matchStatus === 'suggested') {
            return (
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => handleToggleItemMatch(rowIndex)}
                  title={`اقتراح: ${row.matchedProductName ?? ''} — انقر للموافقة وتعبئة بيانات المخزون`}
                  className="inline-flex items-center gap-1 rounded-full bg-amber-100 px-2 py-0.5 text-[10px] font-black text-amber-800 hover:bg-amber-200 dark:bg-amber-950/50 dark:text-amber-300"
                >
                  <Sparkle size={10} /> مقترح
                </button>
                {explorerBtn}
              </div>
            );
          }
          return (
            <div className="flex items-center gap-1">
              <button
                type="button"
                onClick={() => handleToggleItemMatch(rowIndex)}
                title="انقر للبحث في مستكشف الأصناف الذكي أو سيُنشأ كصنف جديد"
                className="inline-flex items-center gap-1 rounded-full bg-blue-100 px-2 py-0.5 text-[10px] font-black text-blue-700 hover:bg-blue-200 dark:bg-blue-950/50 dark:text-blue-300"
              >
                <Plus size={10} /> جديد
              </button>
              {explorerBtn}
            </div>
          );
        },
      },
      {
        header: mode === 'invoice' ? 'اسم القطعة' : 'اسم الصنف',
        accessor: (row: ExtractedInvoiceItem) => (
          <div className="flex flex-col">
            <span className="font-bold">{row.name}</span>
            {row.mathWarning && (
              <span className="text-[10px] font-bold text-rose-600">{row.mathWarning}</span>
            )}
          </div>
        ),
        isEditable: true,
        accessorKey: 'name',
      },
      {
        header: 'الشركة الصانعة',
        accessor: (row: ExtractedInvoiceItem) => row.brand || '-',
        isEditable: true,
        accessorKey: 'brand',
        width: '105px',
        className: 'text-blue-600 font-bold',
      },
      {
        header: 'رقم القطعة',
        accessor: (row: ExtractedInvoiceItem) => row.partNumber || '-',
        isEditable: true,
        accessorKey: 'partNumber',
        width: '125px',
        className: 'font-mono text-[11px]',
      },
      {
        header: 'الكمية',
        accessor: (row: ExtractedInvoiceItem) =>
          mode === 'invoice' ? row.quantity : (row.stock_quantity ?? row.quantity),
        isEditable: true,
        accessorKey: mode === 'invoice' ? 'quantity' : 'stock_quantity',
        width: '72px',
        className: 'text-center font-mono font-bold',
        footer: (data: ExtractedInvoiceItem[]) => (
          <span className="font-mono font-black">
            {data.reduce((s, r) => s + (Number(r.quantity) || 0), 0)}
          </span>
        ),
      },
      {
        header: mode === 'invoice' ? `السعر (${detectedCurrency})` : `التكلفة (${detectedCurrency})`,
        accessor: (row: ExtractedInvoiceItem) => {
          const catalogCost = Number(row.catalogCostPrice ?? 0) || 0;
          return (
            <div className="flex flex-col items-center leading-tight">
              <span className="font-mono font-bold text-rose-600">
                {mode === 'invoice' ? row.unitPrice : (row.cost_price ?? row.unitPrice)}
              </span>
              {catalogCost > 0 && (
                <span className="font-mono text-[10px] font-bold text-slate-500 dark:text-slate-400">
                  مخزون: {catalogCost}
                </span>
              )}
            </div>
          );
        },
        isEditable: true,
        accessorKey: mode === 'invoice' ? 'unitPrice' : 'cost_price',
        width: '105px',
        className: 'text-center font-mono',
      },
      {
        header: `الإجمالي (${detectedCurrency})`,
        accessor: (row: ExtractedInvoiceItem) =>
          Math.max(0, (Number(row.quantity) || 0) * (Number(row.unitPrice) || 0) - (Number(row.discount) || 0)).toFixed(2),
        width: '115px',
        className:
          'bg-emerald-50/50 dark:bg-emerald-900/10 font-mono text-center font-black text-emerald-700 dark:text-emerald-400',
        footer: () => (
          <span className="font-mono text-xs font-black text-emerald-700 dark:text-emerald-400">
            {liveMath.mathCheck.linesSum.toFixed(2)} {detectedCurrency}
          </span>
        ),
      },
      {
        header: ' ',
        accessor: (row: ExtractedInvoiceItem) => (
          <button
            type="button"
            onClick={() => setExtractedItems(prev => prev.filter(i => i.id !== row.id))}
            className="rounded p-1 text-rose-400 hover:bg-rose-50 hover:text-rose-600"
            title="حذف السطر"
          >
            <X size={13} />
          </button>
        ),
        width: '36px',
      },
    ],
    [detectedCurrency, extractedItems, liveMath.mathCheck.linesSum, mode]
  );

  return (
    <div className="animate-in fade-in font-cairo flex h-full flex-col gap-3 duration-300">
      {step === 'upload' ? (
        <SmartImportUploadZone
          mode={mode}
          isProcessing={isProcessing}
          progressStage={progressStage}
          qualityMode={qualityMode}
          onQualityModeChange={setQualityMode}
          onFilesSelected={files => {
            void runExtraction(files, qualityMode);
          }}
          fileInputRef={fileInputRef}
        />
      ) : (
        <div className="flex h-full flex-col overflow-hidden rounded-2xl border border-slate-200 bg-[var(--app-surface)] shadow-sm dark:border-slate-800">
          {/* Executive Top Bar */}
          <div className="z-20 flex shrink-0 flex-wrap items-center justify-between gap-2 bg-slate-900 px-3 py-2 text-white">
            <div className="flex flex-wrap items-center gap-2">
              <div className="flex items-center gap-1.5">
                <div className="rounded-lg bg-blue-600 p-1 shadow">
                  <Sparkles size={13} />
                </div>
                <span className="text-xs font-black">مراجعة الفاتورة المستخرجة</span>
              </div>

              {/* Supplier Selector / Name */}
              <div className="flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-800 px-2 py-1">
                <User size={12} className="text-blue-400" />
                <select
                  value={selectedSupplierId}
                  onChange={e => {
                    const id = e.target.value;
                    setSelectedSupplierId(id);
                    const found = catalogSuppliers.find(s => s.id === id);
                    if (found) setDetectedSupplier(found.name);
                  }}
                  className="max-w-[160px] cursor-pointer bg-slate-800 text-xs font-bold text-white outline-none"
                  aria-label="اختيار المورد"
                >
                  <option value="">
                    {detectedSupplier ? `مورد جديد: ${detectedSupplier}` : 'اختر المورد...'}
                  </option>
                  {catalogSuppliers.map(s => (
                    <option key={s.id} value={s.id}>
                      {s.name}
                    </option>
                  ))}
                </select>
              </div>

              {/* Invoice Number */}
              <div className="flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-800 px-2 py-1">
                <Hash size={11} className="text-slate-400" />
                <input
                  value={detectedInvoiceNumber}
                  onChange={e => setDetectedInvoiceNumber(e.target.value)}
                  placeholder="رقم الفاتورة"
                  className="w-24 bg-transparent font-mono text-xs font-bold text-white outline-none placeholder:text-slate-500"
                />
              </div>

              {/* Issue Date (smooth text input) */}
              <div className="flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-800 px-2 py-1">
                <Calendar size={11} className="text-emerald-400" />
                <InlineDateInput
                  value={detectedIssueDate}
                  onChange={setDetectedIssueDate}
                  className="w-24 bg-transparent text-center font-mono text-xs font-bold text-white outline-none"
                />
              </div>
            </div>

            <div className="flex flex-wrap items-center gap-1.5">
              {/* Currency */}
              <div className="flex items-center rounded-lg border border-slate-700 bg-slate-800 px-2 py-1">
                <DollarSign size={12} className="text-emerald-400" />
                <select
                  value={detectedCurrency}
                  onChange={e => setDetectedCurrency(e.target.value)}
                  className="cursor-pointer bg-slate-800 text-xs font-bold text-white outline-none"
                >
                  {currencyList.map(c => (
                    <option key={c.code} value={c.code}>
                      {c.code}
                    </option>
                  ))}
                </select>
              </div>

              {/* Warehouse */}
              <div className="flex items-center rounded-lg border border-slate-700 bg-slate-800 px-2 py-1">
                <Warehouse size={12} className="text-blue-400" />
                <select
                  value={selectedWarehouseId}
                  onChange={e => setSelectedWarehouseId(e.target.value)}
                  className="max-w-[120px] cursor-pointer bg-slate-800 text-xs font-bold text-white outline-none"
                >
                  {(warehouses as Array<{ id: string; name?: string; name_ar?: string }> | undefined)?.map(
                    w => (
                      <option key={w.id} value={w.id}>
                        {w.name_ar || w.name}
                      </option>
                    )
                  )}
                </select>
              </div>

              {/* Re-run with DeepSeek R1 Reasoner */}
              {preparedAssets.length > 0 && (
                <button
                  type="button"
                  disabled={isProcessing}
                  onClick={() => {
                    setQualityMode('high_accuracy');
                    void runExtraction([], 'high_accuracy', preparedAssets);
                  }}
                  className="inline-flex items-center gap-1 rounded-lg bg-indigo-600 px-2.5 py-1 text-[11px] font-black text-white transition hover:bg-indigo-500 disabled:opacity-50"
                  title="إعادة قراءة الفاتورة بدقة أعلى عبر DeepSeek R1 Reasoner"
                >
                  <ShieldCheck size={12} />
                  <span>{isProcessing ? 'جاري التحليل...' : 'تحليل DeepSeek R1'}</span>
                </button>
              )}

              {/* Toggle Preview Pane */}
              {preparedAssets.length > 0 && (
                <button
                  type="button"
                  onClick={() => setShowPreview(v => !v)}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-800 px-2 py-1 text-[11px] font-bold text-slate-200 hover:bg-slate-700"
                >
                  {showPreview ? <EyeOff size={12} /> : <Eye size={12} />}
                  <span>{showPreview ? 'إخفاء الصورة' : 'عرض الصورة'}</span>
                </button>
              )}
            </div>
          </div>

          {/* Math Verification & Matching Status Strip */}
          <div className="flex flex-wrap items-center justify-between gap-2 border-b border-slate-200 bg-slate-50 px-3 py-1.5 text-[11px] dark:border-slate-800 dark:bg-slate-900/70">
            <div className="flex flex-wrap items-center gap-2">
              {liveMath.mathCheck.isBalanced ? (
                <span className="inline-flex items-center gap-1 rounded-full bg-emerald-100 px-2.5 py-0.5 font-black text-emerald-700 dark:bg-emerald-950/50 dark:text-emerald-300">
                  <CheckCircle2 size={12} /> التدقيق الحسابي متوازن 100%
                </span>
              ) : (
                <span className="inline-flex items-center gap-1 rounded-full bg-amber-100 px-2.5 py-0.5 font-black text-amber-800 dark:bg-amber-950/50 dark:text-amber-300">
                  <AlertTriangle size={12} />{' '}
                  {liveMath.warnings[0] ?? 'يوجد فرق حسابي يحتاج مراجعة'}
                </span>
              )}

              {documentGrandTotal !== null && (
                <span className="font-mono font-bold text-slate-600 dark:text-slate-300">
                  إجمالي الورقة: {documentGrandTotal.toFixed(2)} {detectedCurrency}
                </span>
              )}
            </div>

            <div className="flex flex-wrap items-center gap-2 text-[10px] font-black">
              <span className="rounded bg-emerald-100 px-2 py-0.5 text-emerald-700 dark:bg-emerald-950/50 dark:text-emerald-300">
                مطابق: {matchStats.matched}
              </span>
              <span className="rounded bg-amber-100 px-2 py-0.5 text-amber-800 dark:bg-amber-950/50 dark:text-amber-300">
                مقترح: {matchStats.suggested}
              </span>
              <span className="rounded bg-blue-100 px-2 py-0.5 text-blue-700 dark:bg-blue-950/50 dark:text-blue-300">
                أصناف جديدة: {matchStats.created}
              </span>
              {modelUsed && (
                <span className="hidden font-mono text-slate-400 sm:inline">
                  {modelUsed.split('/').pop()} • {(processingMs / 1000).toFixed(1)}s
                </span>
              )}
            </div>
          </div>

          {/* Split-Screen Workspace: Original Invoice Preview + Interactive Table */}
          <div
            className={`grid min-h-[440px] flex-1 gap-2 overflow-hidden bg-slate-50 p-2 dark:bg-slate-950/50 ${
              showPreview && preparedAssets.length > 0 ? 'lg:grid-cols-12' : 'grid-cols-1'
            }`}
          >
            {showPreview && preparedAssets.length > 0 && (
              <div className="lg:col-span-5">
                <InvoicePreviewPane
                  assets={preparedAssets}
                  onClose={() => setShowPreview(false)}
                />
              </div>
            )}

            <div
              className={`flex min-w-0 flex-col overflow-hidden ${
                showPreview && preparedAssets.length > 0 ? 'lg:col-span-7' : 'col-span-1'
              }`}
            >
              <ExcelTable
                columns={columns}
                data={liveMath.verifiedItems}
                resizeStorageKey="smart_import_extracted_items"
                title={`الأصناف المستخرجة — ${extractedItems.length} صنف`}
                subtitle={`المورد: ${detectedSupplier || 'غير محدد'} • العملة: ${detectedCurrency}`}
                colorTheme="blue"
                enablePagination={false}
                showSearch={true}
                emptyMessage="لم يتم استخراج أي أصناف."
                onCellUpdate={async (rowIndex: number, accessorKey: string, value: unknown) => {
                  setExtractedItems(prev => {
                    const updated = [...prev];
                    const row = updated[rowIndex];
                    if (!row) return prev;
                    const nextRow = { ...row };
                    if (
                      accessorKey === 'quantity' ||
                      accessorKey === 'stock_quantity' ||
                      accessorKey === 'unitPrice' ||
                      accessorKey === 'cost_price' ||
                      accessorKey === 'discount'
                    ) {
                      const num = Math.max(0, parseFloat(String(value)) || 0);
                      if (accessorKey === 'quantity' || accessorKey === 'stock_quantity') {
                        nextRow.quantity = num;
                        nextRow.stock_quantity = num;
                      } else if (accessorKey === 'unitPrice' || accessorKey === 'cost_price') {
                        nextRow.unitPrice = num;
                        nextRow.cost_price = num;
                      } else {
                        nextRow.discount = num;
                      }
                      nextRow.lineTotal =
                        Math.round(
                          Math.max(0, nextRow.quantity * nextRow.unitPrice - nextRow.discount) * 100
                        ) / 100;
                    } else if (accessorKey === 'name') {
                      nextRow.name = String(value ?? '');
                    } else if (accessorKey === 'brand') {
                      nextRow.brand = String(value ?? '');
                    } else if (accessorKey === 'partNumber') {
                      nextRow.partNumber = String(value ?? '');
                    }
                    updated[rowIndex] = nextRow;
                    return updated;
                  });
                }}
              />
            </div>
          </div>

          {/* Bottom Action Bar */}
          <div className="flex flex-wrap items-center justify-between gap-2 border-t bg-[var(--app-surface)] px-3 py-2.5 dark:border-slate-800">
            <div className="flex items-center gap-2">
              <Button
                variant="outline"
                onClick={() => {
                  setStep('upload');
                  setExtractedItems([]);
                  setPreparedAssets([]);
                  setSelectedSupplierId('');
                  setDetectedSupplier('');
                }}
                size="sm"
                className="rounded-xl"
              >
                <RefreshCw size={13} /> رفع فاتورة أخرى
              </Button>
              <Button
                variant="outline"
                onClick={handleAddEmptyRow}
                size="sm"
                className="rounded-xl"
              >
                <Plus size={13} /> إضافة سطر
              </Button>
            </div>

            <div className="flex items-center gap-3">
              <div className="hidden text-right sm:block">
                <span className="block text-[10px] font-bold text-slate-400">الإجمالي النهائي</span>
                <span className="font-mono text-sm font-black text-emerald-600 dark:text-emerald-400">
                  {liveMath.mathCheck.expectedGrandTotal.toFixed(2)} {detectedCurrency}
                </span>
              </div>
              <Button
                onClick={() => {
                  void handleConfirm();
                }}
                variant="success"
                size="md"
                isLoading={isConfirming}
                disabled={isConfirming}
                className="rounded-xl shadow-lg shadow-emerald-500/20"
                leftIcon={<ArrowRight size={16} />}
              >
                {mode === 'invoice' ? 'نقل البيانات للفاتورة' : 'اعتماد الكميات في المخزن'}
              </Button>
            </div>
          </div>
        </div>
      )}

      {explorerRowIndex !== null && (
        <Suspense fallback={null}>
          <ProductSelectionModal
            isOpen={true}
            onClose={() => setExplorerRowIndex(null)}
            onSelect={handleSelectProductFromExplorer}
            initialQuery={
              extractedItems[explorerRowIndex]?.partNumber ||
              extractedItems[explorerRowIndex]?.name ||
              ''
            }
            mode="purchase"
            warehouseId={selectedWarehouseId || null}
          />
        </Suspense>
      )}
    </div>
  );
};

export default SmartImportView;
