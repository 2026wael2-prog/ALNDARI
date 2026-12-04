import React from 'react';
import { NavLink, Outlet, useLocation, useNavigate } from 'react-router-dom';
import {
  LayoutDashboard,
  Bot,
  Users,
  ListChecks,
  Handshake,
  Send,
  FileSpreadsheet,
  Settings2,
} from 'lucide-react';
import { cn } from '../../../core/utils';
import { ROUTES } from '../../../core/routes/paths';
import { usePermission } from '../../../core/hooks/usePermission';
import { DesktopAlertsBanner } from '../components/DesktopAlertsBanner';
import { PushAlertsCard } from '../components/PushAlertsCard';
import { useAnalyticsFilterStore } from '../../../core/store/analyticsFilterStore';
import { useAuthStore } from '../../auth/store';
import { canUserSwitchBranches } from '../../branches/store';
import { useBranches } from '../../settings/hooks';

interface ServiceTab {
  to: string;
  end?: boolean;
  label: string;
  icon: React.ComponentType<{ size?: number | string; className?: string }>;
  /** Optional gate — the tab is hidden unless the user holds this permission. */
  permission?: 'debts:manage';
}

/** Each main service of the debts module is a SEPARATE tab/route. */
const SERVICE_TABS: ServiceTab[] = [
  { to: ROUTES.DASHBOARD.DEBTS, end: true, label: 'نظرة عامة', icon: LayoutDashboard },
  { to: ROUTES.DASHBOARD.DEBTS_AGENT, label: 'الوكيل الذكي', icon: Bot },
  { to: ROUTES.DASHBOARD.DEBTS_FOLLOWUP, label: 'المتابعة', icon: Users },
  { to: ROUTES.DASHBOARD.DEBTS_TASKS, label: 'المهام', icon: ListChecks },
  { to: ROUTES.DASHBOARD.DEBTS_PROMISES, label: 'الوعود', icon: Handshake },
  { to: ROUTES.DASHBOARD.DEBTS_OUTBOX, label: 'الرسائل', icon: Send },
  { to: ROUTES.DASHBOARD.DEBTS_STATEMENTS, label: 'كشوف الحساب', icon: FileSpreadsheet },
  {
    to: ROUTES.DASHBOARD.DEBTS_SETTINGS,
    label: 'الإعدادات',
    icon: Settings2,
    permission: 'debts:manage',
  },
];

const DebtsLayout: React.FC = () => {
  const { hasPermission: canManage, isLoading: permissionLoading } = usePermission('debts:manage');
  const { hasPermission: canRead, isLoading: readLoading } = usePermission('debts:read');
  const location = useLocation();
  const navigate = useNavigate();

  // ملاحظة: محرك التنبيهات انتقل إلى هيكل التطبيق (App → DebtAlertsRunner)
  // ليعمل خارج هذا القسم أيضاً؛ استدعاؤه هنا مجدداً كان سيضاعف التسجيل.

  // Keep tabs visible while the permission check is loading to avoid flashing.
  const showManage = permissionLoading || canManage;
  const tabs = SERVICE_TABS.filter(t => !t.permission || showManage);

  // Module-level gate: a member without debts:read gets a clear message
  // instead of a wall of failed queries.
  if (!readLoading && !canRead) {
    return (
      <div className="p-10 text-center max-md:p-6">
        <div className="inline-flex max-w-md flex-col items-center gap-3 rounded-2xl border border-[var(--app-border)] bg-[var(--app-surface)] p-8">
          <span className="text-3xl">🔒</span>
          <h2 className="text-sm font-bold text-[var(--app-text)]">
            لا تملك صلاحية الوصول لبيانات الديون
          </h2>
          <p className="text-[11px] leading-relaxed text-[var(--app-text-secondary)]">
            صلاحية{' '}
            <code dir="ltr" className="font-mono text-blue-600">
              debts:read
            </code>{' '}
            مطلوبة لعرض هذا القسم. يرجى التواصل مع مدير النظام.
          </p>
        </div>
      </div>
    );
  }

  return (
    <div className="space-y-1.5 p-1.5 max-md:space-y-1 max-md:p-1 md:p-2">
      <header className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex items-baseline gap-2">
          <h1 className="text-sm font-extrabold tracking-tight text-[var(--app-text)] md:text-base">
            📍 الديون والتحصيل
          </h1>
          <p className="text-[10px] text-[var(--app-text-secondary)]">
            متابعة الديون، التذكير عبر واتساب، الوعود وكشوف الحساب
          </p>
        </div>
      </header>

      <div className="flex items-center gap-1.5 md:hidden">
      <select
        aria-label="أقسام الديون والتحصيل"
        value={
          [...tabs]
            .sort((a, b) => b.to.length - a.to.length)
            .find(t => location.pathname === t.to || location.pathname.startsWith(`${t.to}/`))?.to ?? tabs[0]?.to ?? ''
        }
        onChange={e => { void navigate(e.target.value); }}
        className="min-w-0 flex-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-2 text-xs font-bold text-[var(--app-text)] md:hidden"
      >
        {tabs.map(t => (
          <option key={t.to} value={t.to}>
            {t.label}
          </option>
        ))}
      </select>
        <PhoneBranchSelect />
      </div>

      <nav className="hidden flex-wrap gap-1 md:flex md:gap-1.5">
        {tabs.map(tab => (
          <NavLink
            key={tab.to}
            to={tab.to}
            {...(tab.end !== undefined ? { end: tab.end } : {})}
            className={({ isActive }) =>
              cn(
                'inline-flex items-center gap-1 rounded-lg px-2.5 py-1 text-[11px] font-bold transition-all md:px-3 md:text-[11px]',
                isActive
                  ? 'bg-gradient-to-r from-blue-600 to-blue-500 text-white shadow-lg shadow-blue-600/25'
                  : 'text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]'
              )
            }
          >
            <tab.icon size={14} />
            {tab.label}
          </NavLink>
        ))}
      </nav>

      <DesktopAlertsBanner />
      <PushAlertsCard />

      <Outlet />
    </div>
  );
};

export default DebtsLayout;

const PhoneBranchSelect: React.FC = () => {
  const { user } = useAuthStore();
  const isManager = canUserSwitchBranches(user);
  const { branchId, setBranchId } = useAnalyticsFilterStore();
  const branchesQuery = useBranches();
  const raw = (branchesQuery as any)?.data ?? (branchesQuery as any);
  const branches: any[] = Array.isArray(raw) ? raw.filter((b: any) => b.status === 'active') : [];
  if (!isManager) return null;
  return (
    <select
      aria-label="تصفية حسب الفرع"
      value={branchId ?? 'ALL'}
      onChange={e => { setBranchId(e.target.value === 'ALL' ? null : e.target.value); }}
      className="min-w-0 flex-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-2 text-xs font-bold text-[var(--app-text)]"
    >
      <option value="ALL">جميع الفروع</option>
      {branches.map(b => (
        <option key={b.id} value={b.id}>{b.name}</option>
      ))}
    </select>
  );
};
