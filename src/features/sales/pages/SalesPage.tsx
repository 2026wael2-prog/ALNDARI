import React, { useState, useEffect, useCallback, lazy, Suspense } from 'react';
import { useSearchParams } from 'react-router-dom';
import {
  ShoppingBag,
  Plus,
  History,
  RefreshCw,
  BarChart3,
  FileText,
  FileEdit,
  ClipboardList,
  Users,
} from 'lucide-react';
import MicroHeader from '@/ui/base/MicroHeader';
import PageLoader from '@/ui/base/PageLoader';
import { useCreateSalesReturn } from '@/features/sales/hooks/index';
import { useTranslation } from '@/lib/hooks/useTranslation';
import { logger } from '@/core/utils/logger';
import { formatLocalDate } from '@/core/utils/dateUtils';
import { getDisplayItemName } from '@/core/utils';
import { useAIPrefillStore } from '@/features/ai/store';
import { useSalesStore } from '@/features/sales/store';
import { useWorkspaceTabStore } from '@/core/store/workspaceTabStore';
import { ROUTES } from '@/core/routes/paths';

const CreateInvoiceView = lazy(() => import('@/features/sales/components/create/CreateInvoiceView'));
const InvoiceListView = lazy(() => import('@/features/sales/components/list/InvoiceListView'));
const SalesDraftsTab = lazy(() => import('@/features/sales/components/drafts/SalesDraftsTab'));
const SalesReturnsView = lazy(() => import('@/features/sales/components/Returns/SalesReturnsView'));
const QuotationsTab = lazy(() => import('@/features/sales/components/quotations/QuotationsTab'));
const InvoiceDetailsModal = lazy(
  () => import('@/features/sales/components/details/InvoiceDetailsModal')
);
const SalesRequisitionsView = lazy(() =>
  import('@/features/sales/components/requisitions/SalesRequisitionsView').then(m => ({
    default: m.SalesRequisitionsView,
  }))
);
const SalesBiView = lazy(() =>
  import('@/features/reports/components/bi/SalesBiView').then(m => ({
    default: m.SalesBiView,
  }))
);
const CustomerBiView = lazy(() =>
  import('@/features/reports/components/bi/CustomerBiView').then(m => ({
    default: m.CustomerBiView,
  }))
);

type SalesViewTab =
  | 'create'
  | 'list'
  | 'drafts'
  | 'returns'
  | 'quotations'
  | 'requisitions'
  | 'bi_sales'
  | 'bi_customers';

const isSalesViewTab = (value: string): value is SalesViewTab =>
  [
    'create',
    'list',
    'drafts',
    'returns',
    'quotations',
    'requisitions',
    'bi_sales',
    'bi_customers',
  ].includes(value);

const SalesPage: React.FC = () => {
  const [searchParams, setSearchParams] = useSearchParams();
  const [activeTab, setActiveTabState] = useState<SalesViewTab>(() => {
    const initialTab = searchParams.get('tab');
    return initialTab && isSalesViewTab(initialTab) ? initialTab : 'list';
  });

  const setActiveTab = useCallback(
    (nextTab: SalesViewTab) => {
      setActiveTabState(nextTab);
      setSearchParams(
        prev => {
          const next = new URLSearchParams(prev);
          if (nextTab === 'list') {
            next.delete('tab');
          } else {
            next.set('tab', nextTab);
          }
          return next;
        },
        { replace: true }
      );
    },
    [setSearchParams]
  );

  useEffect(() => {
    const tabParam = searchParams.get('tab');
    if (tabParam && isSalesViewTab(tabParam)) {
      setActiveTabState(tabParam);
    }
  }, [searchParams]);
  const [viewInvoiceId, setViewInvoiceId] = useState<string | null>(null);
  const [searchTerm, setSearchTerm] = useState('');
  const { t } = useTranslation();
  const createSalesReturn = useCreateSalesReturn();
  const salesItemsCount = useSalesStore(s => s.items.length);

  useEffect(() => {
    useWorkspaceTabStore.getState().setIsDirty(ROUTES.DASHBOARD.SALES, salesItemsCount > 0);
  }, [salesItemsCount]);

  const TABS = [
    { id: 'list' as const, label: t('sales_log'), icon: History },
    { id: 'create' as const, label: t('new_sale'), icon: Plus },
    { id: 'drafts' as const, label: 'المسودات', icon: FileEdit },
    { id: 'requisitions' as const, label: 'المطلوبات', icon: ClipboardList },
    { id: 'returns' as const, label: t('returns'), icon: RefreshCw },
    { id: 'quotations' as const, label: t('quotations'), icon: FileText },
    { id: 'bi_sales' as const, label: 'تقارير المبيعات BI', icon: BarChart3 },
    { id: 'bi_customers' as const, label: 'تحليلات العملاء والولاء', icon: Users },
  ];

  // AI Prefill: consume pending sales invoice intent
  const consumePrefill = useAIPrefillStore((s: any) => s.consumePrefill);
  React.useEffect(() => {
    const aiData = consumePrefill(['create_sales_invoice', 'create_return_sale']);
    if (aiData?.entities) {
      // استخدام getState() بدلاً من hook داخل useEffect لتجنّب حلقة لانهائية
      const { resetCart, setCustomer, setMetadata, calculateTotals } = useSalesStore.getState();
      resetCart();
      const entities = aiData.entities;
      if (entities.partyName) {
        // id فارغ عمداً: معرف وهمي قد يسبب خطأ مفتاح أجنبي عند الحفظ،
        // والعربة تقبل partyId فارغ (يعامل كعميل نقدي مع الاحتفاظ بالاسم)
        setCustomer({ id: '', name: entities.partyName });
      }
      if (entities.paymentMethod) {
        setMetadata('invoiceType', entities.paymentMethod === 'credit' ? 'credit' : 'cash');
      }
      if (entities.items && entities.items.length > 0) {
        const newItems = entities.items.map((item: any) => ({
          id: crypto.randomUUID(),
          productId: item.productId || '',
          sku: item.sku || '',
          name: item.productName || 'صنف غير محدد',
          partNumber: item.productCode || '',
          brand: item.manufacturer || '',
          quantity: item.quantity || 1,
          basePrice: item.unitPrice || 0,
          price: item.unitPrice || 0,
          discount: 0,
          costPrice: 0,
        }));
        useSalesStore.setState({ items: newItems });
        calculateTotals();
      }
      setActiveTab('create');
    }
    // consumePrefill هو المعرّف الوحيد المستقر — useSalesStore ثابت دائماً وإضافته
    // تُسبّب حلقة لانهائية؛ setActiveTab من useState مستقر بطبيعته.
  }, [consumePrefill]);

  const handleReturnAction = async (invoice: any, items: any[]) => {
    if (!invoice || items.length === 0) return;

    logger.debug('SalesPage', 'Processing return', {
      invoiceId: invoice.id,
      itemCount: items.length,
    });

    try {
      await createSalesReturn.mutateAsync({
        invoiceId: invoice.id,
        partyId: invoice.party?.id || invoice.party_id || undefined,
        paymentMethod: invoice.payment_method || 'cash',
        items: items.map(item => ({
          productId: item.product_id || item.productId || (item.product?.id ?? item.id),
          name: getDisplayItemName(item, 'صنف مرتجع'),
          quantity: Number(item.quantity ?? item.returnQuantity ?? 1),
          unitPrice: Number(item.unit_price ?? item.unitPrice ?? 0),
          costPrice: Number(item.cost_price ?? item.costPrice ?? 0),
        })),
        returnReason: 'مرتجع مبيعات',
        status: 'posted',
        issueDate: formatLocalDate(),
        currency: invoice.currency_code || invoice.currency || 'SAR',
        exchangeRate: invoice.exchange_rate ?? 1,
        notes: `مرتجع للفاتورة #${invoice.invoice_number || ''}`,
      });
      setViewInvoiceId(null);
      // cache is invalidated by useCreateSalesReturn's onSuccess via invalidateByPreset
    } catch (error) {
      logger.error('SalesPage', 'Return failed', error);
    }
  };

  const renderContent = () => {
    switch (activeTab) {
      case 'create':
        return (
          <CreateInvoiceView
            onSuccess={() => {
              setActiveTab('list');
            }}
          />
        );
      case 'list':
        return (
          <InvoiceListView
            viewType="sale"
            searchTerm={searchTerm}
            onViewDetails={setViewInvoiceId}
          />
        );
      case 'drafts':
        return (
          <SalesDraftsTab
            searchTerm={searchTerm}
            onViewDetails={setViewInvoiceId}
            onResumeDraft={() => {
              setActiveTab('create');
            }}
          />
        );
      case 'returns':
        return <SalesReturnsView searchTerm={searchTerm} onViewDetails={setViewInvoiceId} />;
      case 'quotations':
        return (
          <QuotationsTab
            onConvertToInvoice={() => {
              setActiveTab('create');
            }}
          />
        );
      case 'requisitions':
        return <SalesRequisitionsView />;
      case 'bi_sales':
        return <SalesBiView />;
      case 'bi_customers':
        return <CustomerBiView />;
      default:
        return null;
    }
  };

  return (
    <div className="flex h-full flex-col bg-gray-50 dark:bg-slate-950">
      <MicroHeader
        title={
          activeTab === 'create'
            ? 'فاتورة مبيعات جديدة'
            : activeTab === 'requisitions'
              ? 'المطلوبات وطلبات الشراء'
              : t('sales_management')
        }
        icon={ShoppingBag}
        iconColor="text-emerald-600"
        actions={
          activeTab === 'create' ? (
            <button
              type="button"
              onClick={() => {
                setActiveTab('list');
              }}
              className="flex items-center gap-1.5 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-2.5 py-1 text-xs font-bold text-[var(--app-text)] shadow-xs transition-all hover:bg-[var(--app-surface-hover)] active:scale-95"
            >
              <ShoppingBag size={13} className="text-emerald-500" />
              <span>سجل الفواتير</span>
            </button>
          ) : undefined
        }
        {...(activeTab !== 'create'
          ? {
              tabs: TABS,
              ...(activeTab !== 'requisitions' &&
              activeTab !== 'list' &&
              activeTab !== 'quotations'
                ? {
                    searchPlaceholder: t('search_in_sales_or_customers'),
                    searchValue: searchTerm,
                    onSearchChange: setSearchTerm,
                  }
                : {}),
            }
          : {})}
        activeTab={activeTab}
        onTabChange={id => {
          setActiveTab(id as SalesViewTab);
        }}
      />
      <div className="custom-scrollbar min-h-0 flex-1 overflow-y-auto px-2 pb-16 pt-2">
        <div className="mx-auto max-w-none">
          <Suspense fallback={<PageLoader />}>{renderContent()}</Suspense>
        </div>
      </div>
      {viewInvoiceId && (
        <Suspense fallback={null}>
          <InvoiceDetailsModal
            invoiceId={viewInvoiceId}
            onClose={() => {
              setViewInvoiceId(null);
            }}
            onReturn={handleReturnAction}
          />
        </Suspense>
      )}
    </div>
  );
};

export default SalesPage;
