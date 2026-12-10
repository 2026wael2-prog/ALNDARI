import {
  LayoutDashboard,
  Calculator,
  ShoppingBag,
  ShoppingCart,
  Receipt,
  FileText,
  Wrench,
  Users,
  BarChart3,
  Settings,
  Car,
  HandCoins,
  MessageSquare,
  Scale,
  Headphones,
} from 'lucide-react';
import type { MenuItem } from './types';
import { ROUTES } from './routes/paths';

export const MENU_ITEMS: MenuItem[] = [
  {
    id: 'dashboard',
    labelKey: 'overview',
    icon: LayoutDashboard,
    path: ROUTES.DASHBOARD.ROOT,
    color: 'purple',
  },
  {
    id: 'chat',
    labelKey: 'internal_chat',
    icon: MessageSquare,
    path: ROUTES.DASHBOARD.CHAT,
    requiredPermission: 'sales:read',
    color: 'blue',
  },
  {
    id: 'sales',
    labelKey: 'invoices',
    icon: ShoppingBag,
    path: ROUTES.DASHBOARD.SALES,
    requiredPermission: 'sales:read',
    color: 'green',
  },
  {
    id: 'bonds',
    labelKey: 'receipts',
    icon: FileText,
    path: ROUTES.DASHBOARD.BONDS,
    requiredPermission: 'bonds:read',
    color: 'yellow',
  },
  {
    id: 'debts',
    labelKey: 'debts',
    icon: HandCoins,
    path: ROUTES.DASHBOARD.DEBTS,
    requiredPermission: 'debts:read',
    color: 'red',
  },
  {
    id: 'customer_service',
    labelKey: 'customer_service',
    icon: Headphones,
    path: ROUTES.DASHBOARD.CUSTOMER_SERVICE,
    requiredPermission: 'customers:read',
    color: 'emerald',
  },
  {
    id: 'clients',
    labelKey: 'parties_hub',
    icon: Users,
    path: ROUTES.DASHBOARD.CLIENTS,
    requiredPermission: 'customers:read',
    color: 'emerald',
  },
  {
    id: 'inventory',
    labelKey: 'products',
    icon: Wrench,
    path: ROUTES.DASHBOARD.INVENTORY,
    requiredPermission: 'inventory:read',
    color: 'orange',
  },
  {
    id: 'expenses',
    labelKey: 'expenses',
    icon: Receipt,
    path: ROUTES.DASHBOARD.EXPENSES,
    requiredPermission: 'expenses:read',
    color: 'red',
  },
  {
    id: 'accounting',
    labelKey: 'accounting',
    icon: Calculator,
    path: ROUTES.DASHBOARD.ACCOUNTING,
    requiredPermission: 'accounting:read',
    color: 'indigo',
  },
  {
    id: 'daily_reconciliation',
    labelKey: 'daily_reconciliation',
    icon: Scale,
    path: ROUTES.DASHBOARD.DAILY_RECONCILIATION,
    requiredPermission: 'accounting:read',
    color: 'emerald',
  },
  {
    id: 'vin',
    labelKey: 'vin_intelligence',
    icon: Car,
    path: ROUTES.DASHBOARD.VIN,
    requiredPermission: 'inventory:read',
    color: 'blue',
  },

  {
    id: 'purchases',
    labelKey: 'purchases',
    icon: ShoppingCart,
    path: ROUTES.DASHBOARD.PURCHASES,
    requiredPermission: 'purchases:read',
    color: 'teal',
  },
  {
    id: 'reports',
    labelKey: 'reports',
    icon: BarChart3,
    path: ROUTES.DASHBOARD.REPORTS,
    requiredPermission: 'reports:read',
    color: 'slate',
  },
  {
    id: 'settings',
    labelKey: 'settings',
    icon: Settings,
    path: ROUTES.DASHBOARD.SETTINGS,
    requiredPermission: 'settings:manage',
    color: 'slate',
  },
];

export const APP_NAME = 'Spark';
export const APP_VERSION = '1.0.0';
export const APP_DESCRIPTION = 'نظام متكامل لإدارة الأعمال';

export const STORAGE_KEYS = {
  AUTH_TOKEN: 'auth_token',
  USER_DATA: 'user_data',
  COMPANY_DATA: 'company_data',
  THEME: 'theme',
  LANGUAGE: 'language',
  SIDEBAR_COLLAPSED: 'sidebar_collapsed',
  CLASSIC_RIBBON_COLLAPSED: 'classic_ribbon_collapsed',
  LAST_INVOICE_NUMBER: 'last_invoice_number',
  AUTO_BACKUP: 'alz_auto_backup',
  BACKUP_LOGS: 'alz_backup_logs',
  INVOICE_COL_WIDTHS: 'invoice_col_widths',
  AI_MODEL: 'ai_model',
  COLUMN_RESIZE: 'persist-cols',
  SALES_DRAFT: 'alzhra_sales_draft_v1',
  PURCHASES_DRAFT: 'alzhra_purchases_draft_v1',
  REMEMBER_ME: 'alz_remember_me',
  REMEMBERED_EMAIL: 'alz_remembered_email',
} as const;

/** مفتاح الترجمة الرسمي لمسار قائمة معيّن — المصدر الوحيد للتسميات في كل الواجهات. */
export const getMenuLabelKey = (path: string): string => {
  const item = MENU_ITEMS.find(i => i.path === path);
  if (!item) throw new Error(`No MENU_ITEMS entry for path: ${path}`);
  return item.labelKey;
};
