import React, { useMemo, useState } from 'react';
import {
  RotateCcw,
  Plus,
  Search,
  Download,
  Printer,
  Eye,
  ArrowDownLeft,
  ArrowUpRight,
  Calendar,
  Filter,
  ChevronRight,
  ChevronLeft,
  FileText,
  X,
} from 'lucide-react';
import { cn, formatCurrency, normalizeSearch } from '../../../core/utils';
import { formatLocalDate } from '../../../core/utils/dateUtils';
import { exportReturnsToExcel } from '../../../core/utils/returnsExcelExporter';
import { DEFAULT_COMPANY_NAME_EN } from '../../../core/branding';
import { useSalesReturns } from '../../sales/hooks/useSalesReturns';
import { usePurchaseReturns } from '../../purchases/hooks/usePurchaseReturns';
import {
  normalizeSalesReturn,
  normalizePurchaseReturn,
  type ReturnReportRow,
} from '../../reports/hooks/returnsNormalizers';
import { AdvancedReturnModal } from '../components/AdvancedReturnModal';
import InvoiceDetailsModal from '../../sales/components/details/InvoiceDetailsModal';
import { PurchaseDetailsModal } from '../../purchases/components/PurchaseDetailsModal';
import { CustomizableTableWrapper } from '../../../ui/table-settings/TableSettingsButton';
import type { ReturnType as ModalReturnType } from '../types';

type TabFilter = 'all' | 'sale' | 'purchase';
type PeriodPreset = 'all' | 'today' | 'week' | 'month' | 'year' | 'custom';

const PAGE_SIZE = 50;

const getStatusBadge = (status: string | null): { label: string; className: string } => {
  switch (status) {
    case 'posted':
      return {
        label: 'مرحّل',
        className: 'bg-emerald-500/10 text-emerald-600 dark:text-emerald-400 border-emerald-500/20',
      };
    case 'paid':
      return {
        label: 'مدفوع',
        className: 'bg-blue-500/10 text-blue-600 dark:text-blue-400 border-blue-500/20',
      };
    case 'draft':
    case 'pending':
      return {
        label: 'مسودة',
        className: 'bg-amber-500/10 text-amber-600 dark:text-amber-400 border-amber-500/20',
      };
    case 'cancelled':
    case 'void':
      return {
        label: 'ملغي',
        className: 'bg-rose-500/10 text-rose-600 dark:text-rose-400 border-rose-500/20',
      };
    default:
      return {
        label: status || '—',
        className: 'bg-slate-500/10 text-slate-600 dark:text-slate-400 border-slate-500/20',
      };
  }
};

const getReasonLabel = (reason: string | null): string => {
  if (!reason) return '—';
  switch (reason) {
    case 'defective':
      return 'منتج تالف';
    case 'not_as_described':
      return 'غير مطابق';
    case 'wrong_item':
      return 'صنف خاطئ';
    case 'quality_issue':
      return 'مشكلة جودة';
    case 'changed_mind':
      return 'تغيير رأي';
    case 'expired':
      return 'منتهي الصلاحية';
    case 'other':
      return 'أخرى';
    default:
      return reason;
  }
};

const resolveDateBounds = (
  period: PeriodPreset,
  customStart: string,
  customEnd: string
): { startDate?: string; endDate?: string } => {
  if (period === 'all') return {};
  const now = new Date();
  const today = formatLocalDate(now);
  switch (period) {
    case 'today':
      return { startDate: today, endDate: today };
    case 'week': {
      const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 6);
      return { startDate: formatLocalDate(d), endDate: today };
    }
    case 'month': {
      const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 29);
      return { startDate: formatLocalDate(d), endDate: today };
    }
    case 'year':
      return { startDate: formatLocalDate(new Date(now.getFullYear(), 0, 1)), endDate: today };
    case 'custom':
      return {
        ...(customStart ? { startDate: customStart } : {}),
        ...(customEnd ? { endDate: customEnd } : {}),
      };
  }
};

const ReturnsLogPage: React.FC = () => {
  const [activeTab, setActiveTab] = useState<TabFilter>('all');
  const [period, setPeriod] = useState<PeriodPreset>('all');
  const [customStart, setCustomStart] = useState('');
  const [customEnd, setCustomEnd] = useState('');
  const [statusFilter, setStatusFilter] = useState<string>('all');
  const [searchQuery, setSearchQuery] = useState('');
  const [page, setPage] = useState(1);

  // Modals
  const [createModalType, setCreateModalType] = useState<ModalReturnType | null>(null);
  const [selectedSaleReturnId, setSelectedSaleReturnId] = useState<string | null>(null);
  const [selectedPurchaseReturnId, setSelectedPurchaseReturnId] = useState<string | null>(null);

  const dateBounds = useMemo(
    () => resolveDateBounds(period, customStart, customEnd),
    [period, customStart, customEnd]
  );

  const {
    data: salesReturns,
    isLoading: isLoadingSales,
    refetch: refetchSales,
  } = useSalesReturns({
    startDate: dateBounds.startDate,
    endDate: dateBounds.endDate,
  });

  const {
    data: purchaseReturns,
    isLoading: isLoadingPurchases,
    refetch: refetchPurchases,
  } = usePurchaseReturns();

  const isLoading = isLoadingSales || isLoadingPurchases;

  const allNormalized = useMemo<ReturnReportRow[]>(() => {
    const sales = (salesReturns ?? []).map(normalizeSalesReturn);
    const purchases = (purchaseReturns ?? []).map(normalizePurchaseReturn);

    return [...sales, ...purchases].sort((a, b) => {
      const dateA = a.issue_date || a.created_at || '';
      const dateB = b.issue_date || b.created_at || '';
      if (dateB !== dateA) return dateB.localeCompare(dateA);
      return (b.created_at || '').localeCompare(a.created_at || '');
    });
  }, [salesReturns, purchaseReturns]);

  const filteredRows = useMemo(() => {
    const term = normalizeSearch(searchQuery);
    return allNormalized.filter(row => {
      if (row.status === 'void' || row.status === 'cancelled') {
        if (statusFilter !== row.status) return false;
      }
      if (statusFilter !== 'all' && row.status !== statusFilter) return false;
      if (dateBounds.startDate && row.issue_date && row.issue_date < dateBounds.startDate) {
        return false;
      }
      if (dateBounds.endDate && row.issue_date && row.issue_date > dateBounds.endDate) {
        return false;
      }
      if (term) {
        const hay = [
          row.invoice_number,
          row.party?.name,
          row.reference_invoice?.invoice_number,
          row.return_reason,
          getReasonLabel(row.return_reason),
          row.notes,
        ]
          .filter(Boolean)
          .map(v => normalizeSearch(String(v)))
          .join(' ');
        if (!hay.includes(term)) return false;
      }
      return true;
    });
  }, [allNormalized, statusFilter, dateBounds.startDate, dateBounds.endDate, searchQuery]);

  const tabRows = useMemo(() => {
    if (activeTab === 'all') return filteredRows;
    return filteredRows.filter(r => r.kind === activeTab);
  }, [filteredRows, activeTab]);

  const stats = useMemo(() => {
    let salesCount = 0;
    let salesTotal = 0;
    let purchaseCount = 0;
    let purchaseTotal = 0;

    for (const r of filteredRows) {
      const amount = Number(r.total_amount ?? 0) || 0;
      if (r.kind === 'sale') {
        salesCount += 1;
        salesTotal += amount;
      } else {
        purchaseCount += 1;
        purchaseTotal += amount;
      }
    }

    return {
      totalCount: salesCount + purchaseCount,
      totalAmount: salesTotal + purchaseTotal,
      salesCount,
      salesTotal,
      purchaseCount,
      purchaseTotal,
    };
  }, [filteredRows]);

  const totalPages = Math.max(1, Math.ceil(tabRows.length / PAGE_SIZE));
  const safePage = Math.min(page, totalPages);
  const paginatedRows = useMemo(
    () => tabRows.slice((safePage - 1) * PAGE_SIZE, safePage * PAGE_SIZE),
    [tabRows, safePage]
  );

  const handleOpenRow = (row: ReturnReportRow) => {
    if (row.kind === 'sale') {
      setSelectedSaleReturnId(row.id);
    } else {
      setSelectedPurchaseReturnId(row.id);
    }
  };

  const handleExportExcel = async () => {
    const totalAmount = tabRows.reduce((sum, r) => sum + (Number(r.total_amount ?? 0) || 0), 0);
    await exportReturnsToExcel({
      companyName: DEFAULT_COMPANY_NAME_EN,
      returns: tabRows.map(r => ({
        invoiceNumber: r.invoice_number ?? '',
        issueDate: r.issue_date ?? '',
        customerName: r.party?.name ?? '',
        referenceInvoice: r.reference_invoice?.invoice_number ?? '',
        returnReason: getReasonLabel(r.return_reason),
        items: r.invoice_items?.length ?? 0,
        totalAmount: Number(r.total_amount ?? 0),
        currencyCode: r.currency_code ?? 'SAR',
        status: r.status ?? 'posted',
        notes: r.notes ?? '',
      })),
      summary: {
        totalReturns: totalAmount,
        totalAmount,
        averageAmount: tabRows.length > 0 ? totalAmount / tabRows.length : 0,
        count: tabRows.length,
      },
      type: activeTab === 'purchase' ? 'purchase' : 'sales',
    });
  };

  const handleReturnCreated = () => {
    setCreateModalType(null);
    void refetchSales();
    void refetchPurchases();
  };

  const resetFilters = () => {
    setActiveTab('all');
    setPeriod('all');
    setCustomStart('');
    setCustomEnd('');
    setStatusFilter('all');
    setSearchQuery('');
    setPage(1);
  };

  const hasActiveFilters =
    activeTab !== 'all' || period !== 'all' || statusFilter !== 'all' || searchQuery.trim() !== '';

  return (
    <div className="mx-auto flex w-full max-w-[1600px] flex-col gap-3 p-3 sm:p-4">
      {/* Header Bar */}
      <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-3.5 py-2.5 shadow-sm">
        <div className="flex items-center gap-2.5">
          <div className="flex h-9 w-9 items-center justify-center rounded-lg bg-rose-500/10 text-rose-600 dark:text-rose-400">
            <RotateCcw className="h-5 w-5" />
          </div>
          <div>
            <h1 className="text-sm font-black text-[var(--app-text)] sm:text-base">سجل المرتجعات</h1>
            <p className="text-[10px] font-semibold text-[var(--app-text-secondary)]">
              سجل موحّد لمرتجعات المبيعات ومرتجعات المشتريات مع الفواتير المرجعية
            </p>
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            onClick={() => setCreateModalType('sale')}
            className="inline-flex items-center gap-1.5 rounded-lg bg-rose-600 px-3 py-1.5 text-xs font-bold text-white shadow-sm transition-colors hover:bg-rose-700"
          >
            <Plus className="h-3.5 w-3.5" />
            <span>مرتجع مبيعات</span>
          </button>
          <button
            type="button"
            onClick={() => setCreateModalType('purchase')}
            className="inline-flex items-center gap-1.5 rounded-lg bg-violet-600 px-3 py-1.5 text-xs font-bold text-white shadow-sm transition-colors hover:bg-violet-700"
          >
            <Plus className="h-3.5 w-3.5" />
            <span>مرتجع مشتريات</span>
          </button>
          <button
            type="button"
            onClick={() => void handleExportExcel()}
            disabled={tabRows.length === 0}
            className="inline-flex items-center gap-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface-hover)] px-2.5 py-1.5 text-xs font-bold text-[var(--app-text)] transition-colors hover:bg-emerald-500/10 hover:text-emerald-600 disabled:opacity-40"
            title="تصدير إلى Excel"
          >
            <Download className="h-3.5 w-3.5" />
            <span className="hidden sm:inline">تصدير</span>
          </button>
          <button
            type="button"
            onClick={() => window.print()}
            className="inline-flex items-center gap-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface-hover)] px-2.5 py-1.5 text-xs font-bold text-[var(--app-text)] transition-colors hover:bg-blue-500/10 hover:text-blue-600"
            title="طباعة"
          >
            <Printer className="h-3.5 w-3.5" />
            <span className="hidden sm:inline">طباعة</span>
          </button>
        </div>
      </div>

      {/* High-Density KPI Strip */}
      <div className="grid grid-cols-2 gap-2.5 lg:grid-cols-4">
        <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-3.5 py-2.5 shadow-sm">
          <div className="flex items-center justify-between">
            <span className="text-[11px] font-bold text-[var(--app-text-secondary)]">
              إجمالي المرتجعات
            </span>
            <span className="rounded-full bg-slate-500/10 px-2 py-0.5 text-[10px] font-bold text-slate-600 dark:text-slate-300">
              {stats.totalCount} عملية
            </span>
          </div>
          <div className="mt-1 font-mono text-base font-black text-[var(--app-text)]">
            {formatCurrency(stats.totalAmount, 'SAR')}
          </div>
        </div>

        <div className="rounded-xl border border-rose-500/20 bg-[var(--app-surface)] px-3.5 py-2.5 shadow-sm">
          <div className="flex items-center justify-between">
            <span className="flex items-center gap-1 text-[11px] font-bold text-rose-600 dark:text-rose-400">
              <ArrowDownLeft className="h-3.5 w-3.5" />
              مرتجعات المبيعات
            </span>
            <span className="rounded-full bg-rose-500/10 px-2 py-0.5 text-[10px] font-bold text-rose-600 dark:text-rose-400">
              {stats.salesCount}
            </span>
          </div>
          <div className="mt-1 font-mono text-base font-black text-rose-600 dark:text-rose-400">
            {formatCurrency(stats.salesTotal, 'SAR')}
          </div>
        </div>

        <div className="rounded-xl border border-violet-500/20 bg-[var(--app-surface)] px-3.5 py-2.5 shadow-sm">
          <div className="flex items-center justify-between">
            <span className="flex items-center gap-1 text-[11px] font-bold text-violet-600 dark:text-violet-400">
              <ArrowUpRight className="h-3.5 w-3.5" />
              مرتجعات المشتريات
            </span>
            <span className="rounded-full bg-violet-500/10 px-2 py-0.5 text-[10px] font-bold text-violet-600 dark:text-violet-400">
              {stats.purchaseCount}
            </span>
          </div>
          <div className="mt-1 font-mono text-base font-black text-violet-600 dark:text-violet-400">
            {formatCurrency(stats.purchaseTotal, 'SAR')}
          </div>
        </div>

        <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-3.5 py-2.5 shadow-sm">
          <div className="flex items-center justify-between">
            <span className="text-[11px] font-bold text-[var(--app-text-secondary)]">
              متوسط قيمة المرتجع
            </span>
            <FileText className="h-3.5 w-3.5 text-[var(--app-text-secondary)]" />
          </div>
          <div className="mt-1 font-mono text-base font-black text-[var(--app-text)]">
            {formatCurrency(
              stats.totalCount > 0 ? stats.totalAmount / stats.totalCount : 0,
              'SAR'
            )}
          </div>
        </div>
      </div>

      {/* Filters & Tabs Bar */}
      <div className="flex flex-col gap-2 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-2.5 shadow-sm">
        <div className="flex flex-wrap items-center justify-between gap-2">
          {/* Type Tabs */}
          <div className="flex items-center gap-1 rounded-lg bg-[var(--app-surface-hover)] p-1">
            {(
              [
                { id: 'all', label: 'الكل', count: stats.totalCount },
                { id: 'sale', label: 'مرتجعات المبيعات', count: stats.salesCount },
                { id: 'purchase', label: 'مرتجعات المشتريات', count: stats.purchaseCount },
              ] as const
            ).map(tab => (
              <button
                key={tab.id}
                type="button"
                onClick={() => {
                  setActiveTab(tab.id);
                  setPage(1);
                }}
                className={cn(
                  'inline-flex items-center gap-1.5 rounded-md px-2.5 py-1 text-xs font-bold transition-all',
                  activeTab === tab.id
                    ? 'bg-[var(--app-surface)] text-[var(--app-text)] shadow-sm'
                    : 'text-[var(--app-text-secondary)] hover:text-[var(--app-text)]'
                )}
              >
                <span>{tab.label}</span>
                <span className="rounded-full bg-[var(--app-surface-hover)] px-1.5 py-0.5 text-[10px] font-mono">
                  {tab.count}
                </span>
              </button>
            ))}
          </div>

          {/* Search & Dropdowns */}
          <div className="flex flex-1 flex-wrap items-center justify-end gap-2">
            <div className="relative min-w-[200px] max-w-xs flex-1">
              <Search className="pointer-events-none absolute right-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--app-text-secondary)]" />
              <input
                type="text"
                value={searchQuery}
                onChange={e => {
                  setSearchQuery(e.target.value);
                  setPage(1);
                }}
                placeholder="بحث برقم المرتجع، العميل، المورد، الفاتورة..."
                className="w-full rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] py-1.5 pl-3 pr-8 text-xs text-[var(--app-text)] placeholder:text-[var(--app-text-secondary)] focus:border-blue-500 focus:outline-none"
              />
            </div>

            <div className="flex items-center gap-1.5">
              <Calendar className="h-3.5 w-3.5 text-[var(--app-text-secondary)]" />
              <select
                value={period}
                onChange={e => {
                  setPeriod(e.target.value as PeriodPreset);
                  setPage(1);
                }}
                aria-label="الفترة الزمنية"
                className="rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 text-xs font-semibold text-[var(--app-text)] focus:border-blue-500 focus:outline-none"
              >
                <option value="all">كل الفترات</option>
                <option value="today">اليوم</option>
                <option value="week">آخر 7 أيام</option>
                <option value="month">آخر 30 يوماً</option>
                <option value="year">السنة الحالية</option>
                <option value="custom">فترة مخصصة</option>
              </select>
            </div>

            <div className="flex items-center gap-1.5">
              <Filter className="h-3.5 w-3.5 text-[var(--app-text-secondary)]" />
              <select
                value={statusFilter}
                onChange={e => {
                  setStatusFilter(e.target.value);
                  setPage(1);
                }}
                aria-label="الحالة"
                className="rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2.5 py-1.5 text-xs font-semibold text-[var(--app-text)] focus:border-blue-500 focus:outline-none"
              >
                <option value="all">كل الحالات</option>
                <option value="posted">مرحّل</option>
                <option value="paid">مدفوع</option>
                <option value="draft">مسودة</option>
              </select>
            </div>

            {hasActiveFilters && (
              <button
                type="button"
                onClick={resetFilters}
                className="inline-flex items-center gap-1 rounded-lg border border-rose-500/30 bg-rose-500/10 px-2 py-1.5 text-[11px] font-bold text-rose-600 hover:bg-rose-500/20 dark:text-rose-400"
              >
                <X className="h-3 w-3" />
                مسح
              </button>
            )}
          </div>
        </div>

        {period === 'custom' && (
          <div className="flex flex-wrap items-center gap-2 border-t border-[var(--app-border)] pt-2">
            <label className="flex items-center gap-1.5 text-xs font-semibold text-[var(--app-text-secondary)]">
              <span>من:</span>
              <input
                type="date"
                value={customStart}
                onChange={e => {
                  setCustomStart(e.target.value);
                  setPage(1);
                }}
                className="rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2 py-1 text-xs text-[var(--app-text)]"
              />
            </label>
            <label className="flex items-center gap-1.5 text-xs font-semibold text-[var(--app-text-secondary)]">
              <span>إلى:</span>
              <input
                type="date"
                value={customEnd}
                onChange={e => {
                  setCustomEnd(e.target.value);
                  setPage(1);
                }}
                className="rounded-lg border border-[var(--app-border)] bg-[var(--app-bg)] px-2 py-1 text-xs text-[var(--app-text)]"
              />
            </label>
          </div>
        )}
      </div>

      {/* Main Dense Table */}
      <div className="overflow-hidden rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-sm">
        <CustomizableTableWrapper tableId="returns.log_table" tableTitle="سجل المرتجعات">
          <div className="table-scroll-viewport overflow-x-auto">
            <table className="w-full border-collapse text-right">
              <thead>
                <tr className="border-b border-[var(--app-border)] bg-[var(--app-surface-hover)] text-[11px] font-bold text-[var(--app-text-secondary)]">
                  <th className="px-3 py-2.5">رقم المرتجع</th>
                  <th className="px-3 py-2.5">النوع</th>
                  <th className="px-3 py-2.5">التاريخ</th>
                  <th className="px-3 py-2.5">العميل / المورد</th>
                  <th className="px-3 py-2.5 text-center">الفاتورة الأصلية</th>
                  <th className="px-3 py-2.5 text-center">الأصناف</th>
                  <th className="px-3 py-2.5">سبب الإرجاع</th>
                  <th className="px-3 py-2.5 text-left">المبلغ</th>
                  <th className="px-3 py-2.5 text-center">الحالة</th>
                  <th className="px-3 py-2.5 text-center">إجراء</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[var(--app-border)]">
                {isLoading ? (
                  <tr>
                    <td colSpan={10} className="px-4 py-12 text-center">
                      <div className="inline-flex items-center gap-2 text-xs font-bold text-[var(--app-text-secondary)]">
                        <div className="h-4 w-4 animate-spin rounded-full border-2 border-rose-500 border-t-transparent" />
                        جاري تحميل سجل المرتجعات...
                      </div>
                    </td>
                  </tr>
                ) : paginatedRows.length === 0 ? (
                  <tr>
                    <td colSpan={10} className="px-4 py-12 text-center">
                      <div className="flex flex-col items-center gap-2 text-[var(--app-text-secondary)]">
                        <RotateCcw className="h-8 w-8 opacity-30" />
                        <p className="text-xs font-bold">لا توجد مرتجعات مطابقة لمعايير البحث</p>
                      </div>
                    </td>
                  </tr>
                ) : (
                  paginatedRows.map(row => {
                    const statusBadge = getStatusBadge(row.status);
                    const code = row.currency_code || 'SAR';
                    const isForeign = code !== 'SAR';
                    const baseSar = Number(row.total_amount ?? 0);
                    const rate = Number(row.exchange_rate ?? 1);
                    const docAmount =
                      isForeign && rate > 0 && rate !== 1
                        ? Math.round((baseSar / rate) * 100) / 100
                        : baseSar;

                    return (
                      <tr
                        key={`${row.kind}-${row.id}`}
                        onClick={() => handleOpenRow(row)}
                        className="cursor-pointer transition-colors hover:bg-[var(--app-surface-hover)]"
                      >
                        <td className="px-3 py-2 font-mono text-xs font-bold text-[var(--app-text)]">
                          {row.invoice_number || '—'}
                        </td>
                        <td className="px-3 py-2">
                          <span
                            className={cn(
                              'inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[10px] font-bold',
                              row.kind === 'sale'
                                ? 'bg-rose-500/10 text-rose-600 dark:text-rose-400'
                                : 'bg-violet-500/10 text-violet-600 dark:text-violet-400'
                            )}
                          >
                            {row.kind === 'sale' ? 'مرتجع مبيعات' : 'مرتجع مشتريات'}
                          </span>
                        </td>
                        <td className="px-3 py-2 font-mono text-xs text-[var(--app-text-secondary)]">
                          {row.issue_date || '—'}
                        </td>
                        <td className="px-3 py-2 text-xs font-semibold text-[var(--app-text)]">
                          {row.party?.name || 'عميل نقدي'}
                        </td>
                        <td className="px-3 py-2 text-center">
                          <span className="rounded bg-[var(--app-surface-hover)] px-2 py-0.5 font-mono text-[11px] font-semibold text-[var(--app-text-secondary)]">
                            {row.reference_invoice?.invoice_number || 'غير مرتبط'}
                          </span>
                        </td>
                        <td className="px-3 py-2 text-center font-mono text-xs font-semibold text-[var(--app-text-secondary)]">
                          {row.invoice_items?.length ?? 0}
                        </td>
                        <td className="max-w-[180px] truncate px-3 py-2 text-xs text-[var(--app-text-secondary)]">
                          {getReasonLabel(row.return_reason)}
                        </td>
                        <td className="px-3 py-2 text-left">
                          <span className="font-mono text-xs font-bold text-[var(--app-text)]">
                            {formatCurrency(docAmount, code)}
                          </span>
                          {isForeign && (
                            <span className="block font-mono text-[10px] text-[var(--app-text-secondary)]">
                              ≈ {formatCurrency(baseSar, 'SAR')}
                            </span>
                          )}
                        </td>
                        <td className="px-3 py-2 text-center">
                          <span
                            className={cn(
                              'inline-block rounded-full border px-2 py-0.5 text-[10px] font-bold',
                              statusBadge.className
                            )}
                          >
                            {statusBadge.label}
                          </span>
                        </td>
                        <td className="px-3 py-2 text-center">
                          <button
                            type="button"
                            onClick={e => {
                              e.stopPropagation();
                              handleOpenRow(row);
                            }}
                            className="inline-flex items-center justify-center rounded-lg border border-[var(--app-border)] p-1.5 text-[var(--app-text-secondary)] transition-colors hover:border-blue-500/40 hover:bg-blue-500/10 hover:text-blue-600"
                            title="عرض تفاصيل المرتجع"
                          >
                            <Eye className="h-3.5 w-3.5" />
                          </button>
                        </td>
                      </tr>
                    );
                  })
                )}
              </tbody>
            </table>
          </div>
        </CustomizableTableWrapper>

        {/* Pagination Footer */}
        {tabRows.length > PAGE_SIZE && (
          <div className="flex items-center justify-between border-t border-[var(--app-border)] bg-[var(--app-surface-hover)] px-3.5 py-2">
            <span className="text-[11px] font-semibold text-[var(--app-text-secondary)]">
              عرض {(safePage - 1) * PAGE_SIZE + 1}–{Math.min(safePage * PAGE_SIZE, tabRows.length)}{' '}
              من أصل {tabRows.length} مرتجع
            </span>
            <div className="flex items-center gap-1">
              <button
                type="button"
                disabled={safePage <= 1}
                onClick={() => setPage(p => Math.max(1, p - 1))}
                className="rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] p-1 text-[var(--app-text)] disabled:opacity-40"
              >
                <ChevronRight className="h-4 w-4" />
              </button>
              <span className="px-2 font-mono text-xs font-bold text-[var(--app-text)]">
                {safePage} / {totalPages}
              </span>
              <button
                type="button"
                disabled={safePage >= totalPages}
                onClick={() => setPage(p => Math.min(totalPages, p + 1))}
                className="rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] p-1 text-[var(--app-text)] disabled:opacity-40"
              >
                <ChevronLeft className="h-4 w-4" />
              </button>
            </div>
          </div>
        )}
      </div>

      {/* Create Sales / Purchase Return Modal */}
      {createModalType !== null && (
        <AdvancedReturnModal
          isOpen={true}
          onClose={() => setCreateModalType(null)}
          returnType={createModalType}
          onSuccess={handleReturnCreated}
        />
      )}

      {/* View Sales Return Details */}
      <InvoiceDetailsModal
        invoiceId={selectedSaleReturnId}
        onClose={() => setSelectedSaleReturnId(null)}
      />

      {/* View Purchase Return Details */}
      <PurchaseDetailsModal
        invoiceId={selectedPurchaseReturnId}
        onClose={() => setSelectedPurchaseReturnId(null)}
      />
    </div>
  );
};

export default ReturnsLogPage;
