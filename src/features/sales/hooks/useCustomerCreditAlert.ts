import { useQuery } from '@tanstack/react-query';
import { supabase } from '../../../lib/supabaseClient';
import { useBranchFilter } from '../../branches/hooks/useBranchFilter';

export interface CustomerCreditAlertData {
  partyId: string;
  partyName: string;
  phone?: string | null;
  status?: string | null;
  creditLimit: number;
  paymentTermsDays: number;
  balance: number; // Positive = customer owes us (debt), Negative = we owe customer (credit)
  balancesByCurrency: Array<{
    currency_code: string;
    balance: number;
  }>;
  lastPayment?: {
    id: string;
    amount: number;
    currency_code: string;
    payment_date: string;
    payment_number?: string | null;
    payment_method?: string | null;
  } | null;
}

/**
 * useCustomerCreditAlert
 * Fetches the customer's previous balance (branch-scoped overall + multi-currency) and the last payment/receipt.
 */
export const useCustomerCreditAlert = (
  customerId?: string | null,
  companyId?: string | null
) => {
  const { branchId } = useBranchFilter();

  return useQuery<CustomerCreditAlertData | null>({
    queryKey: ['customer_credit_alert', companyId, branchId, customerId],
    queryFn: async () => {
      if (!customerId || !companyId) return null;

      let paymentQuery = supabase
        .from('payments')
        .select('id, amount, currency_code, payment_date, payment_number, payment_method')
        .eq('company_id', companyId)
        .eq('party_id', customerId)
        .eq('type', 'receipt')
        .neq('status', 'void')
        .is('deleted_at', null);

      if (branchId) {
        paymentQuery = paymentQuery.eq('branch_id', branchId);
      }

      const rpcCall = supabase.rpc as unknown as (
        fn: string,
        args: Record<string, unknown>
      ) => PromiseLike<{ data: unknown; error: unknown }>;

      const [partyRes, balancesRes, currencyBalancesRes, lastPaymentRes] = await Promise.all([
        supabase
          .from('parties')
          .select('id, name, phone, status, credit_limit, payment_terms_days')
          .eq('id', customerId)
          .eq('company_id', companyId)
          .maybeSingle(),
        branchId
          ? rpcCall('fn_canonical_party_balances', {
              p_company_id: companyId,
              p_branch_id: branchId,
            }).then(res => {
              const rows = Array.isArray(res.data)
                ? (res.data as Array<{ party_id?: string; net_base_balance?: number }>)
                : [];
              const hit = rows.find(r => r.party_id === customerId);
              return { data: hit ? { balance: hit.net_base_balance ?? 0 } : { balance: 0 } };
            })
          : supabase
              .from('party_balances')
              .select('balance')
              .eq('company_id', companyId)
              .eq('party_id', customerId)
              .maybeSingle(),
        branchId
          ? rpcCall('fn_canonical_party_currency_balances', {
              p_company_id: companyId,
              p_branch_id: branchId,
            }).then(res => {
              const rows = Array.isArray(res.data)
                ? (res.data as Array<{
                    party_id?: string;
                    currency_code?: string | null;
                    currency_balance?: number | null;
                  }>)
                : [];
              return {
                data: rows
                  .filter(r => r.party_id === customerId)
                  .map(r => ({
                    currency_code: r.currency_code ?? null,
                    balance: r.currency_balance ?? 0,
                  })),
              };
            })
          : supabase
              .from('party_balances_by_currency')
              .select('currency_code, balance')
              .eq('company_id', companyId)
              .eq('party_id', customerId),
        paymentQuery.order('payment_date', { ascending: false }).limit(1).maybeSingle(),
      ]);

      const partyData = partyRes.data;
      if (!partyData) return null;

      const balancesByCurrency = (currencyBalancesRes.data || []).map((b: { currency_code: string | null; balance: number | null }) => ({
        currency_code: b.currency_code || 'SAR',
        balance: Number(b.balance || 0),
      }));

      // Base currency balance from party_balances (already converted to SAR in SQL; never sum raw multi-currency rows)
      const directBalance = balancesRes.data?.balance ? Number(balancesRes.data.balance) : 0;
      const computedBalance =
        balancesRes.data !== null && balancesRes.data !== undefined
          ? directBalance
          : balancesByCurrency
              .filter(b => (b.currency_code || 'SAR').toUpperCase() === 'SAR')
              .reduce((sum: number, b: { balance: number }) => sum + b.balance, 0);

      return {
        partyId: partyData.id,
        partyName: partyData.name,
        phone: partyData.phone,
        status: partyData.status ?? 'active',
        creditLimit: Number(partyData.credit_limit ?? 0),
        paymentTermsDays: Number(partyData.payment_terms_days ?? 30) || 30,
        balance: computedBalance,
        balancesByCurrency,
        lastPayment: lastPaymentRes.data
          ? {
              id: lastPaymentRes.data.id,
              amount: Number(lastPaymentRes.data.amount || 0),
              currency_code: lastPaymentRes.data.currency_code || 'SAR',
              payment_date: lastPaymentRes.data.payment_date,
              payment_number: lastPaymentRes.data.payment_number,
              payment_method: lastPaymentRes.data.payment_method,
            }
          : null,
      };
    },
    enabled: Boolean(customerId && companyId),
    staleTime: 30 * 1000, // 30 seconds fresh cache
  });
};
