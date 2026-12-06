import { supabase } from '../../lib/supabaseClient';
import type { Database } from '@/core/database.types';
import type { TableUpdate } from '@/core/types/supabase-helpers';
import type {
  CompanyFormData,
  WarehouseFormData,
  FiscalYearFormData,
  ExchangeRateFormData,
  BranchFormData,
} from './types';
import { logger } from '../../core/utils/logger';
import { edgeClient, shouldUseLocalFailover } from '@/core/offline/edgeClient';

export const settingsApi = {
  getCompany: async (companyId: string) => {
    const loadFromEdge = async () => {
      const company = await edgeClient.getReference<Database['public']['Tables']['companies']['Row']>(
        'company'
      );
      return { data: company, error: null };
    };

    if (shouldUseLocalFailover()) {
      try {
        const res = await loadFromEdge();
        if (res.data) return res;
      } catch {
        // fallback to cloud below
      }
    }

    // ⚡ maybeSingle (وليس single): عندما لا توجد الشركة أو لا تُرى عبر RLS،
    // .single() تجعل PostgREST يرد بـ HTTP 406 / PGRST116
    // ("JSON object requested, multiple (or no) rows returned") وتُعالجه
    // React Query كخطأ يُعاد 3 مرات — عاصفة طلبات متكررة.
    // maybeSingle ترجع { data: null, error: null } بدلاً من رمي خطأ.
    try {
      const res = await supabase.from('companies').select('*').eq('id', companyId).maybeSingle();
      if (res.error && shouldUseLocalFailover(res.error)) {
        return await loadFromEdge();
      }
      return res;
    } catch (err) {
      if (shouldUseLocalFailover(err)) {
        return await loadFromEdge();
      }
      throw err;
    }
  },

  updateCompany: async (companyId: string, data: CompanyFormData) => {
    return await supabase
      .from('companies')
      .update(data as unknown as TableUpdate<'companies'>)
      .eq('id', companyId)
      .select()
      .single();
  },

  getBranches: async (companyId: string) => {
    const res = await supabase
      .from('branches')
      .select('*, warehouses(id, name_ar, location, is_primary, deleted_at)')
      .eq('company_id', companyId)
      .order('is_main', { ascending: false })
      .order('name', { ascending: true });

    if (res.data) {
      res.data = res.data.map(b => ({
        ...b,
        warehouses: (b.warehouses || [])
          .filter(w => !w.deleted_at)
          .map(w => ({
            ...w,
            name: w.name_ar,
          })),
      }));
    }
    return res;
  },

  createBranch: async (companyId: string, data: BranchFormData) => {
    const { code, integration_mode, ...rest } = data;
    const normalizedCode = code?.trim() ? code.trim().toUpperCase() : null;

    const rpcFn = (supabase as unknown as {
      rpc?: (
        fn: string,
        args: Record<string, unknown>
      ) => Promise<{ data: unknown; error: { code?: string; message?: string } | null }>;
    }).rpc;

    if (typeof rpcFn === 'function') {
      const { data: rpcData, error: rpcError } = await rpcFn(
        'create_branch_with_default_warehouse',
        {
          p_company_id: companyId,
          p_name: rest.name,
          p_code: normalizedCode,
          p_is_main: rest.is_main ?? false,
          p_integration_mode: integration_mode ?? 'direct',
          p_address: rest.address ?? null,
          p_phone: rest.phone ?? null,
          p_email: rest.email ?? null,
          p_status: rest.status ?? 'active',
        }
      );

      if (!rpcError && rpcData) {
        return {
          data: rpcData as Database['public']['Tables']['branches']['Row'],
          error: null,
        };
      }

      if (rpcError) {
        const errCode = rpcError.code || '';
        const errMsg = rpcError.message?.toLowerCase() || '';
        const isMissingRpc =
          errCode === 'PGRST202' ||
          errMsg.includes('could not find the function') ||
          errMsg.includes('404');
        if (!isMissingRpc) {
          return { data: null, error: rpcError };
        }
      }
    }

    const payload = {
      ...rest,
      code: normalizedCode,
      ...(integration_mode ? { integration_mode } : {}),
      company_id: companyId,
    };
    const res = await supabase.from('branches').insert(payload).select().single();

    // التأكد من إنشاء مستودع رئيسي خاص بالفرع الجديد تلقائياً إذا لم ينشئه الـ Trigger بعد
    if (res.data && !res.error) {
      const { data: existingWh } = await supabase
        .from('warehouses')
        .select('id')
        .eq('company_id', companyId)
        .eq('branch_id', res.data.id)
        .is('deleted_at', null)
        .limit(1);

      if (!existingWh || existingWh.length === 0) {
        await supabase.from('warehouses').insert({
          company_id: companyId,
          branch_id: res.data.id,
          name_ar: `مستودع ${res.data.name}`,
          location: res.data.address || null,
          is_primary: true,
          status: 'active',
        });
      }
    }

    return res;
  },

  updateBranch: async (id: string, data: BranchFormData) => {
    const { code, integration_mode, ...rest } = data;
    const payload = {
      ...rest,
      ...(code !== undefined ? { code: code?.trim() ? code.trim().toUpperCase() : null } : {}),
      ...(integration_mode ? { integration_mode } : {}),
    };
    return await supabase.from('branches').update(payload).eq('id', id).select().single();
  },

  deleteBranch: async (id: string) => {
    const res = await supabase.from('branches').delete().eq('id', id);
    // إذا كان الفرع مرتبطاً بفواتير أو مستودعات أو حركات (23503)، نقوم بتعطيله بدلاً من الانهيار
    if (res.error && res.error.code === '23503') {
      return await supabase.from('branches').update({ status: 'inactive' }).eq('id', id);
    }
    return res;
  },

  // إدارة الفريق والدعوات (Team Management)
  getInvitations: async (companyId: string) => {
    return await supabase
      .from('invitations')
      .select('*, branches(name)')
      .eq('company_id', companyId)
      .order('created_at', { ascending: false });
  },
  inviteUser: async (
    email: string,
    role: string,
    companyId: string,
    _userId: string,
    branchId?: string | null
  ) => {
    // استدعاء الدالة الخلفية لإرسال إيميل حقيقي عبر Supabase Auth
    const { data, error } = await supabase.functions.invoke('invite-user', {
      body: {
        email,
        role,
        company_id: companyId,
        branch_id: branchId || null,
      },
    });

    if (error) {
      throw error;
    }

    // الدالة الخلفية ستقوم بإرجاع بيانات الدعوة بعد نجاحها
    return { data, error: null };
  },
  revokeInvitation: async (id: string) => {
    return await supabase.from('invitations').delete().eq('id', id);
  },

  getAuditLogs: async (companyId: string) => {
    return await supabase
      .from('audit_logs')
      .select('*, profiles:user_id(full_name)')
      .eq('company_id', companyId)
      .order('created_at', { ascending: false })
      .limit(100);
  },

  getWarehouses: async (companyId: string, branchId?: string | null) => {
    let query = supabase
      .from('warehouses')
      .select('*')
      .eq('company_id', companyId)
      .is('deleted_at', null)
      .order('name_ar', { ascending: true });

    if (branchId) {
      query = query.eq('branch_id', branchId);
    }

    return await query;
  },

  createWarehouse: async (companyId: string, data: WarehouseFormData) => {
    return await supabase
      .from('warehouses')
      .insert({ ...data, company_id: companyId })
      .select()
      .single();
  },

  deleteWarehouse: async (id: string) => {
    return await supabase
      .from('warehouses')
      .update({ deleted_at: new Date().toISOString() })
      .eq('id', id);
  },

  setPrimaryWarehouse: async (companyId: string, warehouseId: string) => {
    // جلب الفرع التابع له هذا المستودع لحصر إلغاء (is_primary) ضمن نفس الفرع فقط
    const { data: targetWh } = await supabase
      .from('warehouses')
      .select('branch_id')
      .eq('id', warehouseId)
      .maybeSingle();

    let resetQuery = supabase
      .from('warehouses')
      .update({ is_primary: false })
      .eq('company_id', companyId);

    if (targetWh?.branch_id) {
      resetQuery = resetQuery.eq('branch_id', targetWh.branch_id);
    } else {
      resetQuery = resetQuery.is('branch_id', null);
    }

    const { error: resetError } = await resetQuery;
    if (resetError) throw resetError;

    // ثانياً: تعيين المستودع المحدد كأساسي
    const result = await supabase
      .from('warehouses')
      .update({ is_primary: true })
      .eq('id', warehouseId)
      .select()
      .single();

    if (result.error) {
      logger.error(
        'api',
        '[Settings] setPrimaryWarehouse failed, attempting no rollback available:',
        result.error
      );
    }

    return result;
  },

  getSupportedCurrencies: async () => {
    return await supabase.from('supported_currencies').select('*');
  },

  createCurrency: async (data: {
    code: string;
    name_ar: string;
    symbol: string;
    exchange_operator?: 'multiply' | 'divide';
  }) => {
    return await supabase.from('supported_currencies').insert({ ...data, is_base: false });
  },

  deleteCurrency: async (code: string) => {
    return await supabase.from('supported_currencies').delete().eq('code', code);
  },

  getExchangeRates: async (companyId: string) => {
    return await supabase
      .from('exchange_rates')
      .select('*')
      .eq('company_id', companyId)
      .order('effective_date', { ascending: false })
      .order('created_at', { ascending: false });
  },

  updateExchangeRate: async (companyId: string, data: ExchangeRateFormData, userId: string) => {
    return await supabase
      .from('exchange_rates')
      .upsert(
        {
          company_id: companyId,
          currency_code: data.currency_code,
          rate_to_base: data.rate_to_base,
          effective_date: data.effective_date,
          created_by: userId,
        },
        { onConflict: 'company_id,currency_code,effective_date' }
      )
      .select()
      .single();
  },

  getFiscalYears: async (companyId: string) => {
    return await supabase
      .from('fiscal_years')
      .select('*')
      .eq('company_id', companyId)
      .order('start_date', { ascending: false });
  },

  createFiscalYear: async (companyId: string, data: FiscalYearFormData) => {
    return await supabase
      .from('fiscal_years')
      .insert({ ...data, company_id: companyId, is_closed: false })
      .select()
      .single();
  },

  closeFiscalYear: async (id: string) => {
    return await supabase.rpc('fn_close_fiscal_year', {
      p_fiscal_year_id: id,
    });
  },

  /**
   * جلب أسعار الصرف من السوق (Edge Function)
   */
  fetchMarketRates: async (companyId?: string): Promise<unknown> => {
    const result = (await supabase.functions.invoke('fetch-exchange-rates-aden', {
      body: { company_id: companyId },
    })) as { data: unknown; error: { message?: string } | null };
    if (result.error !== null && result.error !== undefined) {
      throw result.error instanceof Error
        ? result.error
        : new Error(result.error.message ?? 'تعذر جلب أسعار الصرف');
    }
    return result.data;
  },
};

export default settingsApi;
