import { useState, useMemo } from 'react';
import { exportReturnsToExcel } from '../../../core/utils/returnsExcelExporter';
import { normalizeSearch } from '../../../core/utils';
import { formatLocalDate } from '../../../core/utils/dateUtils';

import { DEFAULT_COMPANY_NAME_EN } from '@/core/branding';
export type SortField = 'issue_date' | 'total_amount' | 'party_name' | 'invoice_number';
export type SortDirection = 'asc' | 'desc';
export interface ReturnsListRow {
  id: string;
  party: { name: string | null } | null;
  invoice_number: string | null;
  return_reason: string | null;
  issue_date: string | null;
  created_at: string;
  total_amount: number | string | null;
  total_document_amount?: number | string | null;
  currency_code?: string | null;
  exchange_rate: number | string | null;
  status: string | null;
  notes: string | null;
  invoice_items: unknown[] | null;
  reference_invoice?: { invoice_number: string | null } | null;
  reference_invoice_id?: string | null;
}
export interface ReturnsListFilters {
  status: string;
  startDate: string;
  endDate: string;
  minAmount: string;
  maxAmount: string;
  returnReason: string;
}
interface ProcessOptions {
  returns: ReturnsListRow[] | undefined;
  filters: ReturnsListFilters;
  searchTerm: string;
  sortField: SortField;
  sortDirection: SortDirection;
}
interface ExportReturnRow {
  invoiceNumber: string;
  issueDate: string;
  customerName: string;
  supplierName: string;
  referenceInvoice: string;
  returnReason: string;
  items: number;
  totalAmount: number;
  status: string;
  notes: string;
}
interface ReturnsListViewModel {
  localSearchTerm: string;
  setLocalSearchTerm: (value: string) => void;
  showFilters: boolean;
  setShowFilters: (value: boolean) => void;
  filters: ReturnsListFilters;
  setFilters: (value: ReturnsListFilters) => void;
  sortField: SortField;
  setSortField: (value: SortField) => void;
  sortDirection: SortDirection;
  setSortDirection: (value: SortDirection) => void;
  processedReturns: ReturnsListRow[];
  totalAmount: number;
  handleExportExcel: () => Promise<void>;
  clearFilters: () => void;
  hasActiveFilters: boolean;
}

const amountInRange = (row: ReturnsListRow, filters: ReturnsListFilters): boolean => {
  const amount = Number(row.total_amount ?? 0);
  const minMatches = filters.minAmount === '' || amount >= Number(filters.minAmount);
  const maxMatches = filters.maxAmount === '' || amount <= Number(filters.maxAmount);
  return minMatches && maxMatches;
};
const asSearchText = (value: string | null | undefined): string => normalizeSearch(value ?? '');
const matchesSearch = (row: ReturnsListRow, searchTerm: string): boolean => {
  if (searchTerm.trim() === '') return true;
  const query = normalizeSearch(searchTerm);
  if (!query) return true;
  const partyName = row.party === null ? '' : row.party.name;
  const items = Array.isArray(row.invoice_items)
    ? (row.invoice_items as Array<{
        description?: string | null;
        product?: { name_ar?: string | null; part_number?: string | null; sku?: string | null } | null;
      }>)
    : [];
  const matchesItem = items.some(
    it =>
      asSearchText(it.product?.name_ar).includes(query) ||
      asSearchText(it.description).includes(query) ||
      asSearchText(it.product?.part_number).includes(query) ||
      asSearchText(it.product?.sku).includes(query)
  );
  return (
    asSearchText(partyName).includes(query) ||
    asSearchText(row.invoice_number).includes(query) ||
    asSearchText(row.return_reason).includes(query) ||
    asSearchText(row.notes).includes(query) ||
    asSearchText(row.reference_invoice?.invoice_number).includes(query) ||
    matchesItem
  );
};
const matchesReasonFilter = (row: ReturnsListRow, filters: ReturnsListFilters): boolean => {
  if (!filters.returnReason || filters.returnReason === '') return true;
  return asSearchText(row.return_reason).includes(asSearchText(filters.returnReason));
};
const matchesStatusFilter = (row: ReturnsListRow, filters: ReturnsListFilters): boolean => {
  if (!filters.status || filters.status === '') return true;
  return row.status === filters.status;
};
const matchesDateRangeFilter = (row: ReturnsListRow, filters: ReturnsListFilters): boolean => {
  if (!filters.startDate && !filters.endDate) return true;
  const rowDay = (row.issue_date ?? row.created_at ?? '').slice(0, 10);
  if (!rowDay) return false;
  if (filters.startDate && rowDay < filters.startDate) return false;
  if (filters.endDate && rowDay > filters.endDate) return false;
  return true;
};
const matchesFilters = (
  row: ReturnsListRow,
  filters: ReturnsListFilters,
  searchTerm: string
): boolean =>
  amountInRange(row, filters) &&
  matchesStatusFilter(row, filters) &&
  matchesDateRangeFilter(row, filters) &&
  matchesReasonFilter(row, filters) &&
  matchesSearch(row, searchTerm);

const rowDate = (row: ReturnsListRow): number =>
  new Date(row.issue_date ?? row.created_at).getTime();
const rowPartyName = (row: ReturnsListRow): string =>
  row.party === null ? '' : (row.party.name ?? '');
const compareRows = (a: ReturnsListRow, b: ReturnsListRow, sortField: SortField): number => {
  if (sortField === 'issue_date') {
    const diff = rowDate(a) - rowDate(b);
    if (diff !== 0) return diff;
    const createdA = new Date(a.created_at ?? 0).getTime() || 0;
    const createdB = new Date(b.created_at ?? 0).getTime() || 0;
    if (createdA !== createdB) return createdA - createdB;
    return (a.invoice_number ?? '').localeCompare(b.invoice_number ?? '', undefined, {
      numeric: true,
    });
  }
  if (sortField === 'total_amount')
    return Number(a.total_amount ?? 0) - Number(b.total_amount ?? 0);
  if (sortField === 'party_name') return rowPartyName(a).localeCompare(rowPartyName(b));
  return (a.invoice_number ?? '').localeCompare(b.invoice_number ?? '', undefined, {
    numeric: true,
  });
};

const sortRows =
  (sortField: SortField, sortDirection: SortDirection) =>
  (a: ReturnsListRow, b: ReturnsListRow): number => {
    const comparison = compareRows(a, b, sortField);
    return sortDirection === 'asc' ? comparison : -comparison;
  };
const processReturns = ({
  returns,
  filters,
  searchTerm,
  sortField,
  sortDirection,
}: ProcessOptions): ReturnsListRow[] => {
  if (returns === undefined) return [];
  return [...returns]
    .filter(row => matchesFilters(row, filters, searchTerm))
    .sort(sortRows(sortField, sortDirection));
};
const getPartyName = (row: ReturnsListRow, type: 'sales' | 'purchase'): string => {
  const name = rowPartyName(row);
  if (name !== '') return name;
  return type === 'sales' ? 'عميل نقدي' : 'مورد نقدي';
};
const exportNames = (
  row: ReturnsListRow,
  type: 'sales' | 'purchase'
): { customerName: string; supplierName: string } => {
  if (type === 'sales') return { customerName: getPartyName(row, type), supplierName: '' };
  return { customerName: '', supplierName: getPartyName(row, type) };
};
const textOrEmpty = (value: string | null): string => value ?? '';
const exportDate = (row: ReturnsListRow): string =>
  new Date(row.issue_date ?? row.created_at).toLocaleDateString('ar-SA-u-nu-latn');
const exportItems = (row: ReturnsListRow): number =>
  row.invoice_items === null ? 0 : row.invoice_items.length;
// invoices.total_amount is ALREADY stored in base currency (SAR)
const exportAmount = (row: ReturnsListRow): number => Number(row.total_amount ?? 0);
const toExportRow = (row: ReturnsListRow, type: 'sales' | 'purchase'): ExportReturnRow => {
  const names = exportNames(row, type);
  return {
    invoiceNumber: textOrEmpty(row.invoice_number),
    issueDate: exportDate(row),
    ...names,
    referenceInvoice: textOrEmpty(row.reference_invoice?.invoice_number ?? null),
    returnReason: textOrEmpty(row.return_reason),
    items: exportItems(row),
    totalAmount: exportAmount(row),
    status: row.status ?? 'draft',
    notes: textOrEmpty(row.notes),
  };
};
const initialFilters = (): ReturnsListFilters => {
  const today = formatLocalDate();
  return {
    status: '',
    startDate: today,
    endDate: today,
    minAmount: '',
    maxAmount: '',
    returnReason: '',
  };
};

export const useReturnsListView = (
  returns: ReturnsListRow[] | undefined,
  type: 'sales' | 'purchase',
  getFilteredAmount?: (rows: ReturnsListRow[]) => number
): ReturnsListViewModel => {
  const [localSearchTerm, setLocalSearchTerm] = useState('');
  const [showFilters, setShowFilters] = useState(false);
  const [filters, setFilters] = useState<ReturnsListFilters>(initialFilters);
  const [sortField, setSortField] = useState<SortField>('issue_date');
  const [sortDirection, setSortDirection] = useState<SortDirection>('desc');
  const processedReturns = useMemo(
    () =>
      processReturns({ returns, filters, searchTerm: localSearchTerm, sortField, sortDirection }),
    [returns, filters, localSearchTerm, sortField, sortDirection]
  );
  const totalAmount = useMemo(
    () =>
      getFilteredAmount?.(processedReturns) ??
      processedReturns.reduce((sum, row) => sum + exportAmount(row), 0),
    [processedReturns, getFilteredAmount]
  );
  const handleExportExcel = async (): Promise<void> => {
    if (processedReturns.length === 0) return;
    await exportReturnsToExcel({
      companyName: DEFAULT_COMPANY_NAME_EN,
      returns: processedReturns.map(row => toExportRow(row, type)),
      summary: {
        totalReturns: totalAmount,
        totalAmount,
        averageAmount: totalAmount / processedReturns.length,
        count: processedReturns.length,
      },
      type,
    });
  };
  const clearFilters = (): void => {
    setFilters(initialFilters());
    setLocalSearchTerm('');
  };
  const today = formatLocalDate();
  const hasActiveFilters =
    filters.status !== '' ||
    filters.startDate !== today ||
    filters.endDate !== today ||
    filters.minAmount !== '' ||
    filters.maxAmount !== '' ||
    filters.returnReason !== '' ||
    localSearchTerm !== '';
  return {
    localSearchTerm,
    setLocalSearchTerm,
    showFilters,
    setShowFilters,
    filters,
    setFilters,
    sortField,
    setSortField,
    sortDirection,
    setSortDirection,
    processedReturns,
    totalAmount,
    handleExportExcel,
    clearFilters,
    hasActiveFilters,
  };
};
