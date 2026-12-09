import React, { useState, useMemo, useCallback, startTransition } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import {
  LayoutDashboard,
  ShoppingBag,
  ShoppingCart,
  ReceiptText,
  PackageOpen,
  Ellipsis,
  Users,
  Truck,
  Store,
  Wallet,
  DollarSign,
  Calculator,
  BarChart3,
  Settings,
  SlidersHorizontal,
  Link2,
  CalendarDays,
  CreditCard,
  MessageSquare,
} from 'lucide-react';
import { useChatStore } from '../../../features/chat/stores/chatStore';
import { ROUTES } from '../../../core/routes/paths';
import { useTranslation } from '../../../lib/hooks/useTranslation';
import { cn } from '../../../core/utils';
import { prefetchRoute } from '../../../core/utils/routePrefetcher';
import { useVisibleMenuItems } from '../useVisibleMenuItems';
import BottomSheet from '../../base/BottomSheet';

interface MobileBottomNavProps {
  isMoreSheetOpen: boolean;
  onOpenMoreSheet: () => void;
  onCloseMoreSheet: () => void;
}

/**
 * Tactical mobile bottom navigation bar with primary ERP routes and an
 * organized "More" bottom sheet covering all core operational modules.
 * Labels and visibility are unified with Sidebar & Classic Ribbon via `useVisibleMenuItems`.
 */
export const MobileBottomNav = React.memo<MobileBottomNavProps>(
  ({ isMoreSheetOpen, onOpenMoreSheet, onCloseMoreSheet }) => {
  const { t } = useTranslation();
  const location = useLocation();
  const navigate = useNavigate();
  const visibleMenuItems = useVisibleMenuItems();
  const visiblePaths = useMemo(
    () => new Set(visibleMenuItems.map(i => i.path)),
    [visibleMenuItems]
  );

  const navItems = useMemo(
    () =>
      [
        { icon: LayoutDashboard, label: t('overview') || 'الرئيسية', path: ROUTES.DASHBOARD.ROOT },
        { icon: ShoppingBag, label: t('invoices') || 'المبيعات', path: ROUTES.DASHBOARD.SALES },
        {
          icon: ShoppingCart,
          label: t('purchases') || 'المشتريات',
          path: ROUTES.DASHBOARD.PURCHASES,
        },
        { icon: ReceiptText, label: 'السندات', path: ROUTES.DASHBOARD.BONDS },
        { icon: PackageOpen, label: t('products') || 'المخزون', path: ROUTES.DASHBOARD.INVENTORY },
      ].filter(item => visiblePaths.has(item.path)),
    [t, visiblePaths]
  );

  const moreItems = useMemo(
    () =>
      [
        { icon: Users, label: t('customers') || 'العملاء', path: ROUTES.DASHBOARD.CLIENTS },
        { icon: Truck, label: t('suppliers') || 'الموردون', path: ROUTES.DASHBOARD.SUPPLIERS },
        { icon: Store, label: t('pos') || 'نقطة البيع', path: ROUTES.DASHBOARD.POS },
        { icon: CreditCard, label: t('debts') || 'الديون والتحصيل', path: ROUTES.DASHBOARD.DEBTS },
        { icon: Wallet, label: t('expenses') || 'المصروفات', path: ROUTES.DASHBOARD.EXPENSES },
        { icon: DollarSign, label: t('accounting') || 'المحاسبة', path: ROUTES.DASHBOARD.ACCOUNTING },
        { icon: BarChart3, label: t('reports') || 'التقارير', path: ROUTES.DASHBOARD.REPORTS },
        {
          icon: Calculator,
          label: t('commission_dashboard') || 'العمولات',
          path: ROUTES.DASHBOARD.COMMISSIONS,
        },
        {
          icon: SlidersHorizontal,
          label: t('commission_config') || 'إعدادات العمولات',
          path: ROUTES.DASHBOARD.COMMISSIONS_CONFIG,
        },
        {
          icon: Link2,
          label: t('commission_assignments') || 'توزيعات المهندسين',
          path: ROUTES.DASHBOARD.COMMISSIONS_ASSIGNMENTS,
        },
        {
          icon: CalendarDays,
          label: t('commission_periods') || 'دورة حياة الفترات',
          path: ROUTES.DASHBOARD.COMMISSIONS_PERIODS,
        },
        {
          icon: BarChart3,
          label: t('commission_reports') || 'تقارير العمولات',
          path: ROUTES.DASHBOARD.COMMISSIONS_REPORTS,
        },
        { icon: Settings, label: t('settings') || 'الإعدادات', path: ROUTES.DASHBOARD.SETTINGS },
      ].filter(
        item =>
          visiblePaths.has(item.path) ||
          (item.path.startsWith(ROUTES.DASHBOARD.COMMISSIONS) &&
            visiblePaths.has(ROUTES.DASHBOARD.COMMISSIONS))
      ),
    [t, visiblePaths]
  );

  const [showAllCommissions, setShowAllCommissions] = useState(false);
  const secondaryPaths = useMemo(
    () =>
      new Set<string>([
        ROUTES.DASHBOARD.COMMISSIONS_CONFIG,
        ROUTES.DASHBOARD.COMMISSIONS_ASSIGNMENTS,
        ROUTES.DASHBOARD.COMMISSIONS_PERIODS,
        ROUTES.DASHBOARD.COMMISSIONS_REPORTS,
      ]),
    []
  );
  const hasSecondary = moreItems.some(i => secondaryPaths.has(i.path));
  const shownMoreItems = moreItems.filter(i => showAllCommissions || !secondaryPaths.has(i.path));

  const handleNavigate = useCallback(
    (path: string) => {
      startTransition(() => {
        navigate(path);
      });
    },
    [navigate]
  );

  return (
    <>
      <nav
        role="navigation"
        aria-label={t('mobile_navigation') || 'التنقل السفلي'}
        className="no-print bg-[var(--app-surface)] fixed bottom-0 left-0 right-0 z-40 flex h-[calc(3.25rem_+_env(safe-area-inset-bottom))] items-center justify-around gap-0.5 border-t border-[var(--app-border)] px-1 pb-[env(safe-area-inset-bottom)] shadow-[0_-2px_10px_rgba(0,0,0,0.06)] backdrop-blur-md md:hidden"
      >
        {navItems.map(item => {
          const isActive = location.pathname === item.path;
          return (
            <button
              key={item.path}
              onClick={() => handleNavigate(item.path)}
              onTouchStart={() => prefetchRoute(item.path)}
              onMouseEnter={() => prefetchRoute(item.path)}
              aria-label={item.label}
              className={cn(
                'flex h-full min-w-0 flex-1 flex-col items-center justify-center gap-0.5 transition-all duration-200 active:scale-95',
                isActive ? 'text-[var(--accent)] dark:text-[var(--app-text)]' : 'text-[var(--app-text-secondary)]'
              )}
            >
              <div
                className={cn(
                  'rounded-lg px-2 py-0.5 transition-all duration-200',
                  isActive
                    ? 'bg-[var(--accent)] text-white shadow-xs'
                    : 'hover:bg-[var(--app-surface-hover)]'
                )}
              >
                <item.icon size={16} strokeWidth={isActive ? 2.5 : 2} />
              </div>
              <span className="max-w-full truncate px-0.5 text-[10px] font-bold leading-none tracking-tight">
                {item.label}
              </span>
            </button>
          );
        })}

        <button
          onClick={onOpenMoreSheet}
          aria-label={t('more') || 'المزيد'}
          className={cn(
            'flex h-full min-w-0 flex-1 flex-col items-center justify-center gap-0.5 transition-all duration-200 active:scale-95',
            isMoreSheetOpen ? 'text-[var(--accent)]' : 'text-[var(--app-text-secondary)]'
          )}
        >
          <div
            className={cn(
              'rounded-lg px-2 py-0.5 transition-all duration-200',
              isMoreSheetOpen
                ? 'bg-[var(--accent)] text-white shadow-xs'
                : 'hover:bg-[var(--app-surface-hover)]'
            )}
          >
            <Ellipsis size={16} strokeWidth={2} />
          </div>
          <span className="max-w-full truncate px-0.5 text-[10px] font-bold leading-none tracking-tight">
            {t('more') || 'المزيد'}
          </span>
        </button>
      </nav>

      <BottomSheet
        isOpen={isMoreSheetOpen}
        onClose={onCloseMoreSheet}
        title={t('quick_actions') || 'إجراءات سريعة'}
        height="auto"
      >
        <div className="grid grid-cols-3 gap-2 xs:grid-cols-4">
          {shownMoreItems.map(item => {
            const isActive = location.pathname === item.path;
            return (
              <button
                key={item.path}
                onTouchStart={() => prefetchRoute(item.path)}
                onMouseEnter={() => prefetchRoute(item.path)}
                onClick={() => {
                  handleNavigate(item.path);
                  onCloseMoreSheet();
                }}
                aria-label={item.label}
                className={cn(
                  'flex flex-col items-center gap-1.5 rounded-xl p-2.5 transition-all duration-200 active:scale-95',
                  isActive
                    ? 'bg-[var(--accent)]/10 ring-[var(--accent)]/30 text-[var(--accent)] ring-2'
                    : 'bg-[var(--app-bg)] text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]'
                )}
              >
                <div
                  className={cn(
                    'rounded-lg p-2 transition-all',
                    isActive ? 'bg-[var(--accent)] text-white' : 'bg-[var(--app-surface)]'
                  )}
                >
                  <item.icon size={19} strokeWidth={isActive ? 2.5 : 1.75} />
                </div>
                <span className="line-clamp-2 text-center text-[10px] font-bold leading-tight">
                  {item.label}
                </span>
              </button>
            );
          })}
          {hasSecondary && (
            <button
              type="button"
              onClick={() => { setShowAllCommissions(v => !v); }}
              className="flex flex-col items-center gap-1.5 rounded-xl bg-[var(--app-bg)] p-2.5 text-[var(--app-text-secondary)] active:scale-95"
            >
              <div className="rounded-lg bg-[var(--app-surface)] p-2">
                <Ellipsis size={19} strokeWidth={1.75} />
              </div>
              <span className="line-clamp-2 text-center text-[10px] font-bold leading-tight">
                {showAllCommissions ? 'إخفاء إعدادات العمولات' : 'إعدادات العمولات والتقارير'}
              </span>
            </button>
          )}
          <button
            type="button"
            onClick={() => {
              useChatStore.getState().setFloatingOpen(true);
              onCloseMoreSheet();
            }}
            className="flex flex-col items-center gap-1.5 rounded-xl bg-[var(--app-bg)] p-2.5 text-[var(--app-text-secondary)] active:scale-95"
          >
            <div className="rounded-lg bg-[var(--app-surface)] p-2">
              <MessageSquare size={19} strokeWidth={1.75} />
            </div>
            <span className="line-clamp-2 text-center text-[10px] font-bold leading-tight">المحادثات</span>
          </button>
        </div>
      </BottomSheet>
    </>
  );
});
