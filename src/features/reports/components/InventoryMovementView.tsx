import React, { useState, useMemo } from 'react';
import { useItemMovement, useMinimalProducts } from '../../inventory/hooks/index';
import ExcelTable from '../../../ui/common/ExcelTable';
import {
  Search,
  Package,
  History,
  ArrowUpRight,
  ArrowDownRight,
  ArrowLeftRight,
  CheckCircle2,
  Zap,
  BarChart3,
  FileText,
  Edit,
} from 'lucide-react';
import { AreaChart, Area, XAxis, YAxis, ResponsiveContainer } from 'recharts';
import { cn, formatLocalDate } from '@/core/utils';
import { resolveMovementDocumentAction } from '../../inventory/components/audit/movements/movementDocumentUtils';
import {
  MovementDocumentModals,
  type ActiveMovementDocument,
} from '../../inventory/components/audit/movements/MovementDocumentModals';

/** صف حركة مخزون كما يعيده `useItemMovement`. */
interface MovementRow {
  id?: string;
  date?: string;
  entry_date?: string;
  type?: string;
  transaction_type?: string;
  original_type?: string | null;
  reference_type?: string;
  reference_id?: string | null;
  doc_type?: string | null;
  description?: string;
  quantity: number;
  raw_quantity?: number | null;
  balance_after: number | null;
  document_number?: string;
  source_name?: string;
  source_user?: string;
  unit_cost?: number;
  unit_price?: number;
}

const getRowDate = (m: MovementRow): string | undefined => m.date ?? m.entry_date;

const getSignedQty = (m: MovementRow): number => {
  if (typeof m.raw_quantity === 'number') return m.raw_quantity;
  if (m.transaction_type === 'out') return -Math.abs(m.quantity);
  return m.quantity;
};

/** منتج مصغّر كما يعيده `useMinimalProducts`. */
interface MinimalProduct {
  id: string;
  name: string;
  sku: string | null;
}

const InventoryMovementView: React.FC = () => {
  const [selectedProductId, setSelectedProductId] = useState<string>('');
  const [searchQuery, setSearchQuery] = useState('');
  const [isDropdownOpen, setIsDropdownOpen] = useState(false);

  // Date & Type Filtering State
  const [fromDate, setFromDate] = useState<string>(() => formatLocalDate());
  const [toDate, setToDate] = useState<string>(() => formatLocalDate());
  const [movementFilter, setMovementFilter] = useState<'all' | 'in' | 'out'>('all');
  const [activeDocument, setActiveDocument] = useState<ActiveMovementDocument | null>(null);
  const [editingSalesInvoiceId, setEditingSalesInvoiceId] = useState<string | null>(null);

  const { data: allProducts } = useMinimalProducts();
  const { data: movement, isLoading } = useItemMovement(selectedProductId || null);

  const filteredProducts = useMemo(() => {
    if (!searchQuery) return [];
    return (
      allProducts
        ?.filter(
          (p: { name: string; sku: string | null }) =>
            p.name.toLowerCase().includes(searchQuery.toLowerCase()) ||
            (p.sku && p.sku.toLowerCase().includes(searchQuery.toLowerCase()))
        )
        .slice(0, 10) || []
    );
  }, [allProducts, searchQuery]);

  const selectedProduct = useMemo(() => {
    return allProducts?.find((p: { id: string }) => p.id === selectedProductId);
  }, [allProducts, selectedProductId]);

  const filteredMovement = useMemo(() => {
    const movementArr = (movement as unknown as MovementRow[]) || [];
    return movementArr.filter(m => {
      if (movementFilter !== 'all' && m.transaction_type !== movementFilter) return false;
      if (fromDate || toDate) {
        const rawDate = getRowDate(m);
        const d = rawDate ? String(rawDate).slice(0, 10) : '';
        if (!d) return false;
        if (fromDate && d < fromDate) return false;
        if (toDate && d > toDate) return false;
      }
      return true;
    });
  }, [movement, fromDate, toDate, movementFilter]);

  const analysis = useMemo(() => {
    const movementArr = filteredMovement;
    if (!movementArr || movementArr.length === 0) return null;
    // get_item_movements_with_balance returns rows ordered newest-first (DESC)
    const latest = movementArr[0];
    const oldest = movementArr[movementArr.length - 1];
    const totalIn = movementArr.reduce((sum, m) => {
      const q = getSignedQty(m);
      return sum + (q > 0 ? q : 0);
    }, 0);
    const totalOut = movementArr.reduce((sum, m) => {
      const q = getSignedQty(m);
      return sum + (q < 0 ? -q : 0);
    }, 0);
    const currentStock = latest.balance_after ?? 0;
    const startBalance = (oldest.balance_after ?? 0) - getSignedQty(oldest);
    const avgStock = (startBalance + currentStock) / 2;
    const latestDate = getRowDate(latest);

    return {
      currentStock,
      totalIn,
      totalOut,
      turnover: avgStock > 0 ? (totalOut / avgStock).toFixed(1) : 0,
      lastMovement: latestDate ? formatLocalDate(latestDate) : '—',
    };
  }, [filteredMovement]);

  const chartData = useMemo(() => {
    return filteredMovement
      .map((m: MovementRow) => {
        const d = getRowDate(m);
        return {
          date: d ? formatLocalDate(d) : '',
          balance: m.balance_after ?? 0,
        };
      })
      .reverse();
  }, [filteredMovement]);

  const columns = [
    {
      header: 'التاريخ',
      accessor: (row: MovementRow) => {
        const d = getRowDate(row);
        return (
          <span dir="ltr" className="font-mono text-xs font-medium text-slate-500">
            {d ? formatLocalDate(d) : '—'}
          </span>
        );
      },
    },
    {
      header: 'نوع الحركة',
      accessor: (row: MovementRow) => {
        const signedQty = getSignedQty(row);
        let icon = <CheckCircle2 size={12} />;
        let color = 'text-slate-500';
        let bg = 'bg-slate-100 dark:bg-slate-800';
        let label = '---';

        if (signedQty > 0) {
          icon = <ArrowDownRight size={12} />;
          color = 'text-emerald-600';
          bg = 'bg-emerald-500/10 border border-emerald-500/20';
          label = 'وارد';
        } else {
          icon = <ArrowUpRight size={12} />;
          color = 'text-rose-600';
          bg = 'bg-rose-500/10 border border-rose-500/20';
          label = 'صادر';
        }

        if (row.reference_type === 'stock_transfer') {
          icon = <ArrowLeftRight size={12} />;
          label = signedQty > 0 ? 'استلام مناقلة' : 'إرسال مناقلة';
          color = 'text-blue-600';
          bg = 'bg-blue-500/10 border border-blue-500/20';
        } else if (row.reference_type === 'stock_audit') {
          icon = <CheckCircle2 size={12} />;
          label = 'جرد';
          color = 'text-amber-600';
          bg = 'bg-amber-500/10 border border-amber-500/20';
        }

        return (
          <div
            className={cn(
              'mx-auto flex w-fit items-center gap-1.5 rounded-full px-2.5 py-0.5',
              bg,
              color
            )}
          >
            {icon}
            <span className="text-[10px] font-bold">{label}</span>
          </div>
        );
      },
      className: 'text-center',
    },
    {
      header: 'تفاصيل المرجع',
      accessor: (row: MovementRow) => {
        const docAction = resolveMovementDocumentAction({
          reference_id: row.reference_id ?? null,
          doc_type: row.doc_type ?? null,
          reference_type: row.reference_type ?? null,
          original_type: row.original_type ?? null,
          document_number: row.document_number ?? null,
        });
        return (
          <div className="flex flex-col gap-0.5">
            {docAction.canOpenDocument ? (
              <button
                type="button"
                onClick={e => {
                  e.stopPropagation();
                  setActiveDocument({
                    kind: docAction.kind,
                    referenceId: docAction.referenceId!,
                  });
                }}
                className="w-fit text-right text-xs font-black text-blue-600 hover:underline dark:text-blue-400"
                title="فتح أصل المستند"
              >
                {row.document_number || '—'}
              </button>
            ) : (
              <span className="text-xs font-bold text-slate-700 dark:text-slate-200">
                {row.document_number || '—'}
              </span>
            )}
            <span className="text-[10px] text-slate-400">{row.source_name}</span>
          </div>
        );
      },
    },
    {
      header: 'الكمية',
      accessor: (row: MovementRow) => {
        const signedQty = getSignedQty(row);
        return (
          <span
            dir="ltr"
            className={cn(
              'rounded-lg px-2.5 py-0.5 font-mono text-xs font-bold',
              signedQty > 0
                ? 'bg-emerald-50 text-emerald-600 dark:bg-emerald-900/20'
                : 'bg-rose-50 text-rose-600 dark:bg-rose-900/20'
            )}
          >
            {signedQty > 0 ? '+' : ''}
            {signedQty}
          </span>
        );
      },
      className: 'text-center',
    },
    {
      header: 'الرصيد بعد الحركة',
      accessor: (row: MovementRow) => (
        <span
          dir="ltr"
          className="rounded-lg bg-blue-50 px-2.5 py-0.5 font-mono text-xs font-bold text-blue-600 dark:bg-blue-900/20"
        >
          {row.balance_after}
        </span>
      ),
      className: 'text-center',
    },
    {
      header: 'المستخدم',
      accessor: (row: MovementRow) => (
        <span className="text-xs text-slate-500">{row.source_user || 'نظام'}</span>
      ),
      className: 'text-right',
    },
    {
      header: 'إجراءات',
      accessor: (row: MovementRow) => {
        const docAction = resolveMovementDocumentAction({
          reference_id: row.reference_id ?? null,
          doc_type: row.doc_type ?? null,
          reference_type: row.reference_type ?? null,
          original_type: row.original_type ?? null,
          document_number: row.document_number ?? null,
        });
        return (
          <div className="flex items-center justify-center gap-1" onClick={e => e.stopPropagation()}>
            {docAction.canOpenDocument && (
              <button
                type="button"
                onClick={() =>
                  setActiveDocument({
                    kind: docAction.kind,
                    referenceId: docAction.referenceId!,
                  })
                }
                className="inline-flex items-center justify-center rounded-lg border border-blue-200 bg-blue-50/70 p-1.5 text-blue-600 transition-colors hover:bg-blue-600 hover:text-white dark:border-blue-900/50 dark:bg-blue-950/30 dark:text-blue-300"
                title="الوصول لأصل الحركة (عرض المستند)"
              >
                <FileText size={13} />
              </button>
            )}
            {docAction.canEditInvoice && (
              <button
                type="button"
                onClick={() => setEditingSalesInvoiceId(docAction.referenceId!)}
                className="inline-flex items-center justify-center rounded-lg border border-amber-200 bg-amber-50/80 p-1.5 text-amber-700 transition-colors hover:bg-amber-600 hover:text-white dark:border-amber-900/50 dark:bg-amber-950/30 dark:text-amber-300"
                title="تعديل الفاتورة"
              >
                <Edit size={13} />
              </button>
            )}
            {!docAction.canOpenDocument && !docAction.canEditInvoice && (
              <span className="text-[10px] text-slate-400">—</span>
            )}
          </div>
        );
      },
      className: 'text-center',
    },
  ];

  const handleSelectProduct = (product: MinimalProduct) => {
    setSelectedProductId(product.id);
    setSearchQuery(product.name);
    setIsDropdownOpen(false);
  };
  return (
    <div className="animate-in fade-in slide-in-from-bottom-4 space-y-4 pb-6 duration-700 sm:space-y-5">
      {/* Command Center: Advanced Search & Control */}
      <div className="flex flex-col items-stretch justify-between gap-4 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-3.5 shadow-sm sm:p-4 lg:flex-row lg:items-center">
        <div className="relative w-full lg:w-[420px]">
          <label className="mb-1.5 block text-[10px] font-bold uppercase tracking-wider text-slate-400">
            تحديد الصنف المستهدف
          </label>
          <div className="group relative">
            <input
              type="text"
              value={searchQuery}
              onChange={e => {
                setSearchQuery(e.target.value);
                setIsDropdownOpen(true);
              }}
              onFocus={() => {
                setIsDropdownOpen(true);
              }}
              placeholder="ابحث بالاسم أو الباركود أو SKU..."
              className="w-full rounded-xl border border-[var(--app-border)] bg-[var(--app-surface-hover)] py-2 pl-3 pr-10 text-xs font-bold outline-none transition-all focus:border-blue-500 dark:text-slate-100"
            />
            <Search
              className="absolute right-3 top-1/2 -translate-y-1/2 text-slate-400"
              size={16}
            />
          </div>
          {isDropdownOpen && filteredProducts.length > 0 && (
            <div className="absolute left-0 right-0 top-full z-[100] mt-2 max-h-72 overflow-y-auto rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-lg">
              {filteredProducts.map((p: MinimalProduct) => (
                <div
                  key={p.id}
                  onClick={() => {
                    handleSelectProduct(p);
                  }}
                  className="flex cursor-pointer items-center justify-between border-b border-[var(--app-border)] p-3 transition-colors last:border-0 hover:bg-blue-50 dark:hover:bg-blue-900/20"
                >
                  <div className="flex items-center gap-3">
                    <div className="rounded-lg bg-blue-500/10 p-2 text-blue-500">
                      <Package size={16} />
                    </div>
                    <div>
                      <p className="text-xs font-bold">{p.name}</p>
                      <p className="font-mono text-[10px] text-slate-400">{p.sku || 'بدون رمز'}</p>
                    </div>
                  </div>
                  <Zap size={14} className="text-blue-500" />
                </div>
              ))}
            </div>
          )}
        </div>

        {/* Chronological & Direction Filters */}
        <div className="flex w-full flex-wrap items-end gap-3 lg:w-auto">
          <div className="flex items-center gap-1 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface-hover)] p-1">
            {(
              [
                { value: 'all', label: 'الكل' },
                { value: 'in', label: '+ وارد' },
                { value: 'out', label: '- صادر' },
              ] as const
            ).map(opt => (
              <button
                key={opt.value}
                type="button"
                onClick={() => setMovementFilter(opt.value)}
                className={cn(
                  'rounded-lg px-2.5 py-1 text-[11px] font-bold transition-colors',
                  movementFilter === opt.value
                    ? opt.value === 'in'
                      ? 'bg-emerald-600 text-white'
                      : opt.value === 'out'
                        ? 'bg-rose-600 text-white'
                        : 'bg-blue-600 text-white'
                    : 'text-slate-500 hover:text-slate-700 dark:text-slate-300'
                )}
              >
                {opt.label}
              </button>
            ))}
          </div>
          <div className="flex-1 lg:w-36">
            <label className="mb-1.5 block text-[10px] font-bold text-slate-400">من تاريخ</label>
            <input
              type="date"
              value={fromDate}
              onChange={e => {
                setFromDate(e.target.value);
              }}
              className="w-full rounded-xl border border-[var(--app-border)] bg-[var(--app-surface-hover)] px-3 py-1.5 font-mono text-xs font-bold outline-none transition-all focus:border-blue-500 dark:text-white"
            />
          </div>
          <div className="flex-1 lg:w-36">
            <label className="mb-1.5 block text-[10px] font-bold text-slate-400">إلى تاريخ</label>
            <input
              type="date"
              value={toDate}
              onChange={e => {
                setToDate(e.target.value);
              }}
              className="w-full rounded-xl border border-[var(--app-border)] bg-[var(--app-surface-hover)] px-3 py-1.5 font-mono text-xs font-bold outline-none transition-all focus:border-blue-500 dark:text-white"
            />
          </div>
          <div className="flex items-center gap-1 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface-hover)] p-1">
            <button
              type="button"
              onClick={() => {
                const today = formatLocalDate();
                setFromDate(today);
                setToDate(today);
              }}
              className={cn(
                'rounded-lg px-2.5 py-1 text-[10px] font-bold transition-colors',
                fromDate === formatLocalDate() && toDate === formatLocalDate()
                  ? 'bg-blue-600 text-white'
                  : 'text-slate-500 hover:text-slate-700 dark:text-slate-300'
              )}
            >
              اليوم
            </button>
            <button
              type="button"
              onClick={() => {
                setFromDate('');
                setToDate('');
              }}
              className={cn(
                'rounded-lg px-2.5 py-1 text-[10px] font-bold transition-colors',
                fromDate === '' && toDate === ''
                  ? 'bg-blue-600 text-white'
                  : 'text-slate-500 hover:text-slate-700 dark:text-slate-300'
              )}
            >
              الكل
            </button>
          </div>
        </div>
      </div>

      {!selectedProductId ? (
        <div className="flex flex-col items-center justify-center rounded-xl border border-dashed border-[var(--app-border)] bg-[var(--app-surface)] p-10 text-center">
          <div className="mb-3 rounded-xl bg-blue-500/10 p-3 text-blue-500">
            <History size={32} />
          </div>
          <h3 className="mb-1 text-base font-bold text-slate-800 dark:text-white">
            تحليل حركة المخزون
          </h3>
          <p className="max-w-sm text-xs leading-relaxed text-slate-400">
            حدد صنفاً من القائمة أعلاه لعرض السجل المحاسبي واللوجستي الكامل، بما في ذلك التوريد
            والصرف والمناقلات.
          </p>
        </div>
      ) : isLoading ? (
        <div className="flex flex-col items-center justify-center gap-3 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-12 text-center">
          <div className="border-3 h-8 w-8 animate-spin rounded-full border-slate-200 border-t-blue-500" />
          <span className="animate-pulse text-xs font-bold text-slate-400">
            جاري جرد حركة الصنف...
          </span>
        </div>
      ) : (
        <div className="grid grid-cols-1 items-start gap-4 sm:gap-5 lg:grid-cols-12">
          {/* Insights Column */}
          <div className="space-y-4 lg:col-span-4">
            <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-4 shadow-sm">
              <h3 className="mb-4 flex items-center gap-2 text-xs font-bold uppercase tracking-wider text-blue-600 dark:text-blue-400">
                <BarChart3 size={14} /> مؤشرات حركة الصنف
              </h3>

              <div className="space-y-4">
                <div>
                  <p className="mb-1 text-[10px] font-bold uppercase tracking-wider text-slate-400">
                    الرصيد الفعلي الحالي
                  </p>
                  <div className="flex items-baseline gap-2">
                    <h2 className="font-mono text-3xl font-bold text-slate-900 dark:text-white">
                      {analysis?.currentStock || 0}
                    </h2>
                    <span className="text-xs font-semibold text-slate-400">وحدة</span>
                  </div>
                </div>

                <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-surface-hover)] p-3">
                  <p className="mb-1 text-[10px] font-bold text-slate-500">معدل الدوران</p>
                  <span className="font-mono text-xl font-bold text-blue-600 dark:text-blue-400">
                    {analysis?.turnover || 0}
                  </span>
                </div>

                <div className="grid grid-cols-2 gap-3">
                  <div className="rounded-xl border border-emerald-500/20 bg-emerald-500/10 p-3">
                    <div className="mb-1 flex items-center gap-1 text-emerald-600">
                      <ArrowDownRight size={14} />
                      <span className="text-[10px] font-bold">إجمالي الوارد</span>
                    </div>
                    <p className="font-mono text-base font-bold text-emerald-600">
                      +{analysis?.totalIn}
                    </p>
                  </div>
                  <div className="rounded-xl border border-rose-500/20 bg-rose-500/10 p-3">
                    <div className="mb-1 flex items-center gap-1 text-rose-600">
                      <ArrowUpRight size={14} />
                      <span className="text-[10px] font-bold">إجمالي الصادر</span>
                    </div>
                    <p className="font-mono text-base font-bold text-rose-600">
                      -{analysis?.totalOut}
                    </p>
                  </div>
                </div>
              </div>
            </div>

            {/* Chart Card */}
            <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-4 shadow-sm">
              <h4 className="mb-3 text-xs font-bold text-slate-700 dark:text-slate-300">
                مسار الرصيد عبر الزمن
              </h4>
              <div className="h-[140px] w-full">
                <ResponsiveContainer width="100%" height="100%" minWidth={1} minHeight={1}>
                  <AreaChart data={chartData} margin={{ top: 5, right: 5, left: -20, bottom: 0 }}>
                    <XAxis dataKey="date" hide />
                    <YAxis hide />
                    <defs>
                      <linearGradient id="colorBalance" x1="0" y1="0" x2="0" y2="1">
                        <stop offset="5%" stopColor="#3b82f6" stopOpacity={0.3} />
                        <stop offset="95%" stopColor="#3b82f6" stopOpacity={0} />
                      </linearGradient>
                    </defs>
                    <Area
                      type="stepAfter"
                      dataKey="balance"
                      stroke="#3b82f6"
                      strokeWidth={2}
                      fillOpacity={1}
                      fill="url(#colorBalance)"
                    />
                  </AreaChart>
                </ResponsiveContainer>
              </div>
            </div>
          </div>

          {/* Transaction Ledger Table */}
          <div className="lg:col-span-8">
            <div className="overflow-hidden rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-sm">
              <ExcelTable
                columns={columns}
                data={filteredMovement}
                colorTheme="blue"
                title={`سجل حركة الصنف`}
                subtitle={`النشاط المسجل لـ: ${selectedProduct?.name}`}
                emptyMessage="لا توجد حركات مسجلة لهذا الصنف"
              />
            </div>
          </div>
        </div>
      )}

      <MovementDocumentModals
        activeDocument={activeDocument}
        editingSalesInvoiceId={editingSalesInvoiceId}
        onCloseDocument={() => setActiveDocument(null)}
        onCloseEditInvoice={() => setEditingSalesInvoiceId(null)}
      />
    </div>
  );
};

export default InventoryMovementView;
