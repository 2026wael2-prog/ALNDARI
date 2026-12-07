import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/lib/supabaseClient';
import { useAuthStore } from '@/features/auth/store';
import { useFeedbackStore } from '@/features/feedback/store';
import { parseError } from '@/core/utils/errorUtils';

export interface InterbranchFulfillmentOrder {
  id: string;
  invoice_id: string;
  selling_branch_id: string;
  fulfilling_branch_id: string;
  fulfilling_warehouse_id: string;
  product_id: string;
  quantity: number;
  unit_cost: number;
  total_cost: number;
  status: 'pending_pickup' | 'dispatched' | 'delivered' | 'cancelled';
  notes: string | null;
  created_at: string;
  dispatched_at: string | null;
  invoice?: { invoice_number: string | null; party?: { name: string | null } | null } | null;
  product?: { name_ar: string | null; part_number: string | null; sku: string | null } | null;
  selling_branch?: { name_ar: string | null } | null;
  fulfilling_branch?: { name_ar: string | null } | null;
  fulfilling_warehouse?: { name_ar: string | null } | null;
}

export const useInterbranchFulfillmentOrders = (branchId?: string | null) => {
  const { user } = useAuthStore();
  const companyId = user?.company_id;

  return useQuery({
    queryKey: ['interbranch_fulfillment_orders', companyId, branchId],
    queryFn: async (): Promise<InterbranchFulfillmentOrder[]> => {
      if (!companyId) return [];
      let query = supabase
        .from('interbranch_fulfillment_orders')
        .select(
          `
          id, invoice_id, selling_branch_id, fulfilling_branch_id, fulfilling_warehouse_id,
          product_id, quantity, unit_cost, total_cost, status, notes, created_at, dispatched_at,
          invoice:invoices!interbranch_fulfillment_orders_invoice_id_fkey(invoice_number, party:parties(name)),
          product:products!interbranch_fulfillment_orders_product_id_fkey(name_ar, part_number, sku),
          selling_branch:branches!interbranch_fulfillment_orders_selling_branch_id_fkey(name_ar),
          fulfilling_branch:branches!interbranch_fulfillment_orders_fulfilling_branch_id_fkey(name_ar),
          fulfilling_warehouse:warehouses!interbranch_fulfillment_orders_fulfilling_warehouse_id_fkey(name_ar)
        `
        )
        .eq('company_id', companyId)
        .order('created_at', { ascending: false })
        .limit(80);

      if (branchId) {
        query = query.or(`fulfilling_branch_id.eq.${branchId},selling_branch_id.eq.${branchId}`);
      }

      const { data, error } = await query;
      if (error) throw parseError(error);
      return (data ?? []) as unknown as InterbranchFulfillmentOrder[];
    },
    enabled: Boolean(companyId),
    staleTime: 60 * 1000,
  });
};

export const useUpdateInterbranchFulfillmentStatus = () => {
  const queryClient = useQueryClient();
  const { showToast } = useFeedbackStore();

  return useMutation({
    mutationFn: async ({
      orderId,
      status,
      notes,
    }: {
      orderId: string;
      status: 'dispatched' | 'delivered';
      notes?: string;
    }) => {
      const { data, error } = await supabase.rpc('update_interbranch_fulfillment_status', {
        p_order_id: orderId,
        p_status: status,
        ...(notes ? { p_notes: notes } : {}),
      });
      if (error) throw parseError(error);
      return data;
    },
    onSuccess: (_data, vars) => {
      void queryClient.invalidateQueries({ queryKey: ['interbranch_fulfillment_orders'] });
      showToast(
        vars.status === 'delivered'
          ? 'تم تأكيد تسليم القطعة بنجاح'
          : 'تم تحديث حالة الطلب إلى: تم التجهيز والإرسال',
        'success'
      );
    },
    onError: (err: Error) => {
      showToast(err.message || 'تعذر تحديث حالة أمر التسليم', 'error');
    },
  });
};
