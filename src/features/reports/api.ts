import { supabase } from '../../lib/supabaseClient';
import {
  fetchAllQueryPages,
  fetchAllRpcPages,
  runOrderedRangeQuery,
} from '../../core/utils/dataFetching';
import { toBaseCurrency } from '../../core/utils/currencyUtils';
import { logger } from '../../core/utils/logger';

// Typed result shapes for Supabase queries
interface AccountWithLines {
  id: string;
  code: string;
  name_ar: string;
  type: string;
  balance: number;
  journal_entry_lines?: Array<{
    debit_amount: number;
    credit_amount: number;
    journal_entries: { entry_date: string; status: string };
  }>;
}

interface PartyInvoice {
  invoice_number: string | null;
  issue_date: string;
  total_amount: number | null;
  type: string;
  status: string;
}

interface PartyJournal {
  debit_amount: number | null;
  credit_amount: number | null;
  description: string | null;
  journal_entries: {
    entry_number: number;
    entry_date: string;
    description: string | null;
    status: string;
  };
}

interface JournalLineRaw {
  id: string;
  debit_amount: number;
  credit_amount: number;
  description: string | null;
  account_id: string;
  account: { id: string; code: string; name_ar: string; type: string };
  journal: {
    id: string;
    entry_date: string;
    entry_number: number;
    status: string;
    company_id: string;
  };
}

interface PartyWithBalance {
  id: string;
  name: string;
  type: string;
  balance: number;
}

const fetchReceiptAllocationTotals = async (
  companyId: string,
  paymentIds: string[]
): Promise<{ allocMap: Map<string, number>; allocError: { message: string } | null }> => {
  const allocMap = new Map<string, number>();
  const CHUNK_SIZE = 300;
  for (let i = 0; i < paymentIds.length; i += CHUNK_SIZE) {
    const chunkIds = paymentIds.slice(i, i + CHUNK_SIZE);
    const { data: allocRows, error: allocError } = await fetchAllQueryPages<{
      payment_id: string;
      amount: number;
    }>(async (from, to) => {
      const q = supabase
        .from('payment_allocations')
        .select('id, payment_id, amount')
        .eq('company_id', companyId)
        .is('deleted_at', null)
        .in('payment_id', chunkIds)
        .order('id', { ascending: true });
      return await runOrderedRangeQuery<{ payment_id: string; amount: number }>(q, from, to, '');
    });

    if (allocError !== null && allocError !== undefined) {
      return { allocMap, allocError: allocError as { message: string } };
    }

    for (const a of allocRows) {
      allocMap.set(a.payment_id, (allocMap.get(a.payment_id) ?? 0) + a.amount);
    }
  }
  return { allocMap, allocError: null };
};

export const reportsApi = {
  /**
   * Fetch accounting data with journal lines
   */
  getAccountingData: async (companyId: string, branchId?: string | null) => {
    const todayStr = new Date().toISOString().slice(0, 10);
    const [{ data: accounts, error: accErr }, tbRes] = await Promise.all([
      supabase
        .from('accounts')
        .select('id, code, name_ar, type')
        .eq('company_id', companyId)
        .is('deleted_at', null),
      fetchAllRpcPages<{
        account_id: string;
        balance: number;
      }>(
        supabase,
        'report_trial_balance',
        {
          p_company_id: companyId,
          p_from: '1970-01-01',
          p_to: todayStr,
          ...(branchId !== undefined && branchId !== null && branchId !== ''
            ? { p_branch_id: branchId }
            : {}),
        },
        ['account_code', 'account_id']
      ),
    ]);

    if (accErr !== null) {
      return { data: null, error: { message: accErr.message } };
    }
    if (tbRes.error !== null && tbRes.error !== undefined) {
      return { data: null, error: tbRes.error as { message: string } };
    }

    const balanceMap = new Map(tbRes.data.map(b => [b.account_id, b.balance || 0]));

    const merged = accounts.map(a => ({
      ...a,
      journal_entry_lines: [],
      balance: balanceMap.get(a.id) ?? 0,
    }));

    return {
      data: merged as AccountWithLines[],
      error: null,
    };
  },

  // استخدام دالة SQL المحسنة مع التصفح الكامل لجلب جميع حسابات ميزان المراجعة بدون اقتطاع 1000 صف
  getTrialBalanceRPC: async (
    companyId: string,
    fromDate: string,
    toDate: string,
    branchId?: string | null
  ) => {
    return await fetchAllRpcPages<{
      account_id: string;
      account_code: string;
      account_name: string;
      account_type: string;
      total_debit: number;
      total_credit: number;
      balance: number;
    }>(
      supabase,
      'report_trial_balance',
      {
        p_company_id: companyId,
        p_from: fromDate,
        p_to: toDate,
        ...(branchId !== undefined && branchId !== null && branchId !== ''
          ? { p_branch_id: branchId }
          : {}),
      },
      ['account_code', 'account_id']
    );
  },


  // جلب كشف حساب لجهة معينة (عميل أو مورد)
  getPartyLedger: async (partyId: string) => {
    const [{ data: invoices }, { data: rawJournals }] = await Promise.all([
      fetchAllQueryPages<PartyInvoice>(async (from, to) => {
        const firstOrd = supabase
          .from('invoices')
          .select('id, invoice_number, issue_date, total_amount, type, status')
          .eq('party_id', partyId)
          .is('deleted_at', null)
          .neq('status', 'void')
          .neq('status', 'cancelled')
          .order('issue_date', { ascending: true });
        return await runOrderedRangeQuery<PartyInvoice>(firstOrd, from, to);
      }),
      fetchAllQueryPages<PartyJournal & { journal_entries?: { reference_type?: string | null; description?: string | null } }>(
        async (from, to) => {
          const firstOrd = supabase
            .from('journal_entry_lines')
            .select(
              `
        id, debit_amount, credit_amount, description,
        journal_entries!inner ( entry_number, entry_date, description, status, reference_type )
      `
            )
            .eq('party_id', partyId)
            .is('deleted_at', null)
            .is('journal_entries.deleted_at', null)
            .eq('journal_entries.status', 'posted')
            .order('journal_entries(entry_date)', { ascending: true });
          return await runOrderedRangeQuery(firstOrd, from, to);
        }
      ),
    ]);

    const journals = rawJournals.filter(j => {
      const je = j.journal_entries;
      return !(je.reference_type === 'opening' && (je.description ?? '').includes('ترحيل إقفال'));
    });

    return { invoices, journals };
  },

  // جلب البيانات الخام للتقارير المخصصة الأخرى عند الحاجة
  getJournalLinesRaw: async (
    companyId: string,
    fromDate?: string,
    toDate?: string,
    branchId?: string | null
  ) => {
    let query = supabase
      .from('journal_entry_lines')
      .select(
        `
        id, debit_amount, credit_amount, description, account_id,
        account:accounts!inner(id, code, name_ar, type),
        journal:journal_entries!inner(id, entry_date, entry_number, status, company_id, branch_id)
      `
      )
      .eq('journal.company_id', companyId)
      .eq('journal.status', 'posted');

    if (branchId !== undefined && branchId !== null && branchId !== '') {
      query = query.eq('journal.branch_id', branchId);
    }
    if (fromDate !== undefined && fromDate !== '') query = query.gte('journal.entry_date', fromDate);
    if (toDate !== undefined && toDate !== '') query = query.lte('journal.entry_date', toDate);

    return (await query) as unknown as {
      data: JournalLineRaw[] | null;
      error: { message: string } | null;
    };
  },

  getPartiesWithBalances: async (companyId: string, branchId?: string | null) => {
    const PAGE_SIZE = 1000;
    const fetchAllPartiesRows = async () => {
      const rows: Array<{ id: string; name: string; type: string }> = [];
      let from = 0;
      while (true) {
        let q = supabase
          .from('parties')
          .select('id, name, type')
          .eq('company_id', companyId)
          .is('deleted_at', null)
          .order('name', { ascending: true })
          .order('id', { ascending: true })
          .range(from, from + PAGE_SIZE - 1);

        if (branchId) {
          q = q.eq('branch_id', branchId);
        }

        const { data, error } = await q;
        if (error) return { data: null, error };
        const batch = (data ?? []) as Array<{ id: string; name: string; type: string }>;
        rows.push(...batch);
        if (batch.length < PAGE_SIZE) break;
        from += PAGE_SIZE;
      }
      return { data: rows, error: null };
    };

    const fetchBalancesFast = async (): Promise<{
      data: Array<{ party_id: string; balance: number }> | null;
      error: unknown;
    }> => {
      const { data: canonData, error: canonErr } = await fetchAllRpcPages<{
        party_id: string;
        net_base_balance: number;
      }>(
        supabase,
        'fn_canonical_party_balances',
        {
          p_company_id: companyId,
          p_branch_id: branchId ?? null,
        },
        ['party_id']
      );

      if (!canonErr) {
        return {
          data: canonData.map(r => ({
            party_id: r.party_id,
            balance: Number(r.net_base_balance) || 0,
          })),
          error: null,
        };
      }

      // Never fall back to company-wide balances when filtering a single branch
      if (branchId) {
        return { data: null, error: canonErr };
      }

      const { data: jsonData, error: jsonErr } = await supabase.rpc(
        'get_party_balances_by_company_json',
        { p_company_id: companyId }
      );

      if (!jsonErr && Array.isArray(jsonData)) {
        return { data: jsonData as Array<{ party_id: string; balance: number }>, error: null };
      }

      return await fetchAllRpcPages<{ party_id: string; balance: number }>(
        supabase,
        'get_party_balances_by_company',
        { p_company_id: companyId },
        ['party_id']
      );
    };

    const [{ data: parties, error: partiesErr }, { data: balances, error: balancesErr }] =
      await Promise.all([fetchAllPartiesRows(), fetchBalancesFast()]);

    if (partiesErr || !parties) {
      return { data: null, error: partiesErr ?? { message: 'Failed to fetch parties' } };
    }
    if (balancesErr) {
      return { data: null, error: balancesErr as { message: string } };
    }

    const balanceMap = new Map((balances ?? []).map(b => [b.party_id, Number(b.balance)]));

    const merged = parties.map(p => ({
      ...p,
      balance: balanceMap.get(p.id) ?? 0,
    }));

    return { data: merged as PartyWithBalance[], error: null };
  },

  getCompanyCurrency: async (companyId: string) => {
    return (await supabase
      .from('companies')
      .select('base_currency')
      .eq('id', companyId)
      .single()) as unknown as {
      data: { base_currency: string } | null;
      error: { message: string } | null;
    };
  },

  getDebtAgingInvoices: async (companyId: string, branchId?: string | null) => {
    // [CROSS-BRANCH FIX] Exclude internal cross-branch invoices (suffixed -INT)
    // They are cost-price transfers, not real customer debts.
    return (await fetchAllQueryPages(async (from, to) => {
      let query = supabase
        .from('invoices')
        .select(
          'id, invoice_number, issue_date, due_date, total_amount, paid_amount, status, type, party_id, parties(name, type), currency_code, exchange_rate'
        )
        .eq('company_id', companyId)
        .eq('type', 'sale')
        .neq('payment_method', 'cash')
        .is('deleted_at', null)
        .not('invoice_number', 'ilike', '%-INT')
        .in('status', ['posted', 'confirmed', 'partially_paid']);

      if (branchId) {
        query = query.eq('branch_id', branchId);
      }

      const firstOrdered = query.order('due_date', { ascending: true });
      return await runOrderedRangeQuery(firstOrdered, from, to);
    })) as unknown as {
      data: Array<{
        id: string;
        invoice_number: string | null;
        issue_date: string;
        due_date: string | null;
        total_amount: number;
        paid_amount: number;
        status: string;
        type: string;
        party_id: string | null;
        parties: { name: string; type: string } | null;
        currency_code: string | null;
        exchange_rate: number | null;
      }> | null;
      error: { message: string } | null;
    };
  },

  /**
   * Fetch unpaid credit sales returns and posted customer receipt bonds (with allocations)
   * so Debt Aging deducts unallocated bonds and credit returns per AGENTS.md Rule 3.
   */
  getDebtAgingCredits: async (companyId: string, branchId?: string | null) => {
    interface CreditReturnRow {
      id: string;
      party_id: string | null;
      total_amount: number;
      paid_amount: number;
      currency_code: string | null;
      exchange_rate: number | null;
    }
    interface ReceiptRow {
      id: string;
      party_id: string | null;
      amount: number;
      currency_code: string | null;
      exchange_rate: number | null;
    }

    const [returnsRes, receiptsRes] = await Promise.all([
      fetchAllQueryPages<CreditReturnRow>(async (from, to) => {
        let returnsQuery = supabase
          .from('invoices')
          .select('id, party_id, total_amount, paid_amount, currency_code, exchange_rate')
          .eq('company_id', companyId)
          .in('type', ['sale_return', 'return_sale'])
          .neq('payment_method', 'cash')
          .is('deleted_at', null)
          .not('invoice_number', 'ilike', '%-INT')
          .in('status', ['posted', 'confirmed', 'partially_paid']);

        if (branchId !== undefined && branchId !== null && branchId !== '') {
          returnsQuery = returnsQuery.eq('branch_id', branchId);
        }

        return await runOrderedRangeQuery<CreditReturnRow>(
          returnsQuery.order('id', { ascending: true }),
          from,
          to,
          ''
        );
      }),
      fetchAllQueryPages<ReceiptRow>(async (from, to) => {
        let receiptsQuery = supabase
          .from('payments')
          .select('id, party_id, amount, currency_code, exchange_rate, parties!inner(type)')
          .eq('company_id', companyId)
          .eq('type', 'receipt')
          .eq('status', 'posted')
          .is('deleted_at', null)
          .in('parties.type', ['customer', 'both']);

        if (branchId !== undefined && branchId !== null && branchId !== '') {
          receiptsQuery = receiptsQuery.eq('branch_id', branchId);
        }

        return await runOrderedRangeQuery<ReceiptRow>(
          receiptsQuery.order('id', { ascending: true }),
          from,
          to,
          ''
        );
      }),
    ]);

    if (returnsRes.error !== null && returnsRes.error !== undefined) {
      return {
        creditReturns: [],
        unallocatedReceipts: [],
        error: returnsRes.error as { message: string },
      };
    }
    if (receiptsRes.error !== null && receiptsRes.error !== undefined) {
      return {
        creditReturns: [],
        unallocatedReceipts: [],
        error: receiptsRes.error as { message: string },
      };
    }

    const { allocMap, allocError } = await fetchReceiptAllocationTotals(
      companyId,
      receiptsRes.data.map(r => r.id)
    );
    if (allocError !== null) {
      return {
        creditReturns: [],
        unallocatedReceipts: [],
        error: allocError,
      };
    }

    // payments.amount is in DOCUMENT currency, whereas payment_allocations.amount is in BASE currency (SAR).
    // Convert payment amount to SAR first before subtracting SAR allocations to prevent YER/SAR unit mismatch.
    const unallocatedReceipts = receiptsRes.data
      .map(r => {
        const curr = (r.currency_code ?? 'SAR').toUpperCase().trim();
        let paymentBaseSar = 0;
        try {
          paymentBaseSar = toBaseCurrency({
            amount: r.amount,
            currency_code: curr,
            exchange_rate: curr === 'SAR' ? (r.exchange_rate ?? 1) : r.exchange_rate,
          });
        } catch (convErr) {
          logger.error(
            'reportsApi',
            `Invalid FX rate for unallocated receipt party=${r.party_id ?? 'unknown'} currency=${curr}:`,
            convErr
          );
          return null;
        }
        return {
          party_id: r.party_id,
          unallocated_amount: Math.max(0, paymentBaseSar - (allocMap.get(r.id) ?? 0)),
          currency_code: 'SAR' as const,
          exchange_rate: 1,
        };
      })
      .filter((r): r is NonNullable<typeof r> => r !== null && r.unallocated_amount > 0.01);

    return {
      creditReturns: returnsRes.data,
      unallocatedReceipts,
      error: null as { message: string } | null,
    };
  },

  getDailySalesInvoices: async (
    companyId: string,
    fromDateISO: string,
    branchId?: string | null
  ) => {
    // [CROSS-BRANCH FIX] Exclude internal cross-branch invoices (suffixed -INT)
    // from daily sales totals to prevent double-counting revenue.
    return (await fetchAllQueryPages(async (from, to) => {
      let query = supabase
        .from('invoices')
        .select(
          'id, invoice_number, issue_date, total_amount, total_document_amount, status, type, party_id, parties(name), exchange_rate, currency_code'
        )
        .eq('company_id', companyId)
        .in('type', ['sale', 'sale_return', 'return_sale'])
        .neq('status', 'void')
        .is('deleted_at', null)
        .not('invoice_number', 'ilike', '%-INT')
        .gte('issue_date', fromDateISO);

      if (branchId !== undefined && branchId !== null && branchId !== '') {
        query = query.eq('branch_id', branchId);
      }

      const firstOrdered = query.order('issue_date', { ascending: false });
      return await runOrderedRangeQuery(firstOrdered, from, to);
    })) as unknown as {
      data: Array<{
        id: string;
        invoice_number: string | null;
        issue_date: string;
        total_amount: number;
        total_document_amount?: number | null;
        status: string;
        type: string;
        party_id: string | null;
        parties: { name: string } | null;
        exchange_rate: number | null;
        currency_code: string | null;
      }> | null;
      error: { message: string } | null;
    };
  },

  getOperationalExpensesDetailed: async (
    companyId: string,
    fromDateISO: string,
    toDateISO: string,
    branchId?: string | null
  ) => {
    return await supabase.rpc('report_operational_expenses_detailed', {
      p_company_id: companyId,
      p_from: fromDateISO,
      p_to: toDateISO,
      ...(branchId !== undefined && branchId !== null && branchId !== ''
        ? { p_branch_id: branchId }
        : {}),
    });
  },

  getOperationalExpensesLines: async (
    companyId: string,
    fromDateISO: string,
    branchId?: string | null
  ) => {
    interface ExpenseLineRow {
      id: string;
      debit_amount: number;
      credit_amount: number;
      description: string | null;
      branch_id: string | null;
      account: { id: string; code: string; name_ar: string; type: string };
      journal: {
        id: string;
        entry_date: string;
        status: string;
        company_id: string;
        branch_id: string | null;
        reference_type?: string | null;
      };
    }
    const res = await fetchAllQueryPages<ExpenseLineRow>(async (from, to) => {
      let query = supabase
        .from('journal_entry_lines')
        .select(
          `
          id, debit_amount, credit_amount, description, branch_id,
          account:accounts!inner(id, code, name_ar, type),
          journal:journal_entries!inner(id, entry_date, status, company_id, branch_id, reference_type)
        `
        )
        .eq('journal.company_id', companyId)
        .eq('journal.status', 'posted')
        .is('deleted_at', null)
        .is('journal.deleted_at', null)
        .eq('account.type', 'expense')
        .neq('account.code', '5100')
        .not('account.code', 'like', '51%')
        .gte('journal.entry_date', fromDateISO);

      if (branchId !== undefined && branchId !== null && branchId !== '') {
        query = query.eq('journal.branch_id', branchId);
      }

      return await runOrderedRangeQuery<ExpenseLineRow>(
        query.order('id', { ascending: true }),
        from,
        to,
        ''
      );
    });
    if (res.error !== null && res.error !== undefined) {
      return res;
    }
    return {
      ...res,
      data: res.data.filter(row => row.journal.reference_type !== 'fiscal_year_closing'),
    };
  },

  fetchInvoiceNumbersByIds: async (
    companyId: string,
    invoiceIds: string[]
  ): Promise<Record<string, string>> => {
    if (!companyId || invoiceIds.length === 0) return {};
    const entries: Array<[string, string]> = [];
    const CHUNK_SIZE = 100;
    for (let i = 0; i < invoiceIds.length; i += CHUNK_SIZE) {
      const chunk = invoiceIds.slice(i, i + CHUNK_SIZE);
      const { data, error } = await supabase
        .from('invoices')
        .select('id, invoice_number')
        .eq('company_id', companyId)
        .in('id', chunk);
      if (error) throw error;
      for (const r of data ?? []) {
        entries.push([r.id, r.invoice_number ?? '']);
      }
    }
    return Object.fromEntries(entries);
  },
};
