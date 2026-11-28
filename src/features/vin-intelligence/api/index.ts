/**
 * VIN Intelligence — API Layer
 * Single boundary for all Supabase + Edge Function calls.
 * Layer: Component → Hook → Service → API → Supabase
 */

import { supabase } from '../../../lib/supabaseClient';
import { logger } from '../../../core/utils/logger';
import type { TableInsert } from '../../../core/types/supabase-helpers';
import type {
  ExtractedPart,
  MatchingInventoryProduct,
  PartInventoryMatch,
  VehicleInfo,
  VehicleProductLink,
} from '../types';

type RawProductWithStock = NonNullable<VehicleProductLink['product']> & {
  product_stock?: Array<{ quantity?: number | null }> | null;
};

type RawVehicleProductRow = Omit<VehicleProductLink, 'product'> & {
  product?: RawProductWithStock | null;
};

export function mapVehicleProductRows(rows: unknown[]): VehicleProductLink[] {
  if (!Array.isArray(rows)) return [];
  return (rows as RawVehicleProductRow[]).map(row => {
    if (row.product == null) {
      return { ...row, product: null };
    }
    const { product_stock: stockRows, ...restProduct } = row.product;
    const stockList = Array.isArray(stockRows) ? stockRows : [];
    const totalQuantity = stockList.reduce((sum, entry) => {
      const q =
        typeof entry?.quantity === 'number' && Number.isFinite(entry.quantity) ? entry.quantity : 0;
      return sum + q;
    }, 0);
    return {
      ...row,
      product: {
        ...restProduct,
        quantity: totalQuantity,
      },
    };
  });
}

export function formatVinDecodeError(error: unknown): string {
  const errObj =
    error != null && typeof error === 'object' ? (error as Record<string, unknown>) : {};
  const ctx =
    errObj.context != null && typeof errObj.context === 'object'
      ? (errObj.context as Record<string, unknown>)
      : {};
  const status =
    typeof errObj.status === 'number'
      ? errObj.status
      : typeof ctx.status === 'number'
        ? ctx.status
        : undefined;
  const rawCode = errObj.code ?? ctx.code;
  const code =
    typeof rawCode === 'string' || typeof rawCode === 'number'
      ? String(rawCode).toUpperCase()
      : '';
  const rawMessage =
    error instanceof Error
      ? error.message
      : typeof errObj.message === 'string'
        ? errObj.message
        : '';
  const msg = rawMessage.toLowerCase();
  const errName = error instanceof Error ? error.name : '';

  if (status === 429 || code === 'RATE_LIMIT' || msg.includes('rate limit') || msg.includes('429')) {
    return 'تم تجاوز الحد المسموح لطلبات فك الشاصي، انتظر دقيقة وحاول مجدداً';
  }
  if (
    status === 401 ||
    code === 'UNAUTHORIZED' ||
    msg.includes('unauthorized') ||
    msg.includes('401') ||
    msg.includes('expired token')
  ) {
    return 'انتهت جلسة الدخول، يرجى إعادة تسجيل الدخول والمحاولة مجدداً';
  }
  if (status === 400 || code === 'INVALID_VIN' || msg.includes('invalid vin')) {
    return 'رقم الشاصي غير صالح (يجب أن يكون 11–17 خانة بدون الأحرف I, O, Q)';
  }
  if (
    errName === 'FunctionsFetchError' ||
    msg.includes('failed to fetch') ||
    msg.includes('failed to send a request') ||
    msg.includes('network') ||
    msg.includes('cors')
  ) {
    return 'تعذر الاتصال بخدمة فك الشاصي، تحقق من الإنترنت وحاول مرة أخرى';
  }
  return 'فشل فك الشاصي، حاول مرة أخرى';
}

export const vinApi = {
  /** Structural VIN → vehicle resolution via vin_prefix (DB only) */
  resolveVehicleFromVin: async (vin: string) => {
    const { data, error } = await supabase.rpc('resolve_vehicle_from_vin', { p_vin: vin });
    if (error) throw error;
    return data as { found: boolean; vin: string; vehicle: Record<string, unknown> | null };
  },

  /** Find or create a canonical vehicle record in vehicles catalog (RPC) */
  ensureVehicle: async (vehicle: VehicleInfo): Promise<string | null> => {
    const { data, error } = await supabase.rpc('ensure_vehicle', {
      p_make: vehicle.make,
      ...(vehicle.model != null ? { p_model: vehicle.model } : {}),
      ...(vehicle.year != null
        ? { p_year: vehicle.year }
        : vehicle.yearStart != null
          ? { p_year: vehicle.yearStart }
          : {}),
      ...(vehicle.engine != null ? { p_engine: vehicle.engine } : {}),
      ...(vehicle.bodyType != null ? { p_body_type: vehicle.bodyType } : {}),
      ...(vehicle.driveType != null ? { p_drive_type: vehicle.driveType } : {}),
      ...(vehicle.fuelType != null ? { p_fuel_type: vehicle.fuelType } : {}),
      ...(vehicle.transmission != null ? { p_transmission: vehicle.transmission } : {}),
      ...(vehicle.region != null ? { p_region: vehicle.region } : {}),
    });
    if (error) {
      logger.error('VinAPI', 'ensureVehicle failed', error);
      return null;
    }
    return data;
  },

  /** Hybrid VIN decode: vPIC → DB → AI (Edge Function) */
  decodeVin: async (body: {
    vin: string;
    mode?: 'hybrid' | 'db' | 'ai';
    provider?: string;
    model?: string;
  }) => {
    const { data, error } = await supabase.functions.invoke('vin-decode', { body });
    if (error) {
      logger.error('VinAPI', 'decodeVin failed', error);
      throw new Error(formatVinDecodeError(error));
    }
    return data as {
      found: boolean;
      source: 'db' | 'ai' | 'vpic';
      vin: string;
      vehicle: Record<string, unknown> | null;
      confidence: 'high' | 'medium' | 'low' | null;
      raw_ai?: unknown;
    };
  },

  /** Inventory products matching a vehicle (Internal Compatibility Graph) */
  getMatchingInventoryProducts: async (
    companyId: string,
    make: string,
    model?: string | null,
    year?: number | null
  ): Promise<MatchingInventoryProduct[]> => {
    const { data, error } = await supabase.rpc('get_matching_inventory_products', {
      p_company_id: companyId,
      p_vehicle_make: make,
      ...(model != null ? { p_vehicle_model: model } : {}),
      ...(year != null ? { p_year: year } : {}),
    });
    if (error) throw error;
    return (data ?? []) as unknown as MatchingInventoryProduct[];
  },

  /** Real parts lookup via megazip.net catalog (no AI) */
  searchPartsByNumber: async (partNumber: string) => {
    const { data, error } = await supabase.functions.invoke('vin-parts', {
      body: { action: 'searchByPart', partNumber },
    });
    if (error) {
      logger.error('VinAPI', 'searchPartsByNumber failed', error);
      throw new Error('فشل البحث عن القطعة، حاول مرة أخرى');
    }
    return data as {
      source: string;
      parts: Array<{ partNumber: string; name: string; make: string | null }>;
    };
  },

  // ── vin_analyses ─────────────────────────────────────────
  listVinAnalyses: async (companyId: string) => {
    // Prefer updated_at ordering (added by migration 20260814000005).
    // If that column is missing on the server (migration not applied yet),
    // PostgREST answers 400 → fall back to created_at ordering so the list
    // keeps working and stops spamming the console with errors.
    const query = () =>
      supabase.from('vin_analyses').select('*').eq('company_id', companyId).limit(50);

    const { data, error } = await query()
      .order('updated_at', { ascending: false })
      .order('created_at', { ascending: false });
    if (!error) return data ?? [];

    logger.warn(
      'VinAPI',
      'order by updated_at failed (migration 20260814000005 missing on server?) — retrying with created_at only',
      error
    );

    const { data: fallback, error: fallbackError } = await query().order('created_at', {
      ascending: false,
    });
    if (fallbackError) throw fallbackError;
    return fallback ?? [];
  },

  saveVinAnalysis: async (payload: TableInsert<'vin_analyses'>) => {
    // PostgREST expects COLUMN names in `on_conflict` (not the constraint name).
    // Passing the constraint name ("uq_vin_analyses_company_vin") returns 400:
    //   column "uq_vin_analyses_company_vin" does not exist
    const { data, error } = await supabase
      .from('vin_analyses')
      .upsert(payload, { onConflict: 'company_id,vin' })
      .select()
      .single();
    if (error) throw error;
    return data;
  },

  deleteVinAnalysis: async (id: string) => {
    const { error } = await supabase.from('vin_analyses').delete().eq('id', id);
    if (error) throw error;
  },

  // ── vehicle_products (vehicle ↔ product links) ───────────
  listVehicleProducts: async (
    vehicleId: string,
    companyId?: string
  ): Promise<VehicleProductLink[]> => {
    let query = supabase
      .from('vehicle_products')
      .select(
        `
        id,
        company_id,
        vehicle_id,
        product_id,
        fitment_status,
        source,
        created_at,
        created_by,
        product:products (
          id,
          name_ar,
          sku,
          part_number,
          brand,
          sale_price,
          cost_price,
          status,
          product_stock ( quantity )
        )
      `
      )
      .eq('vehicle_id', vehicleId);

    if (companyId) {
      query = query.eq('company_id', companyId);
    }

    const { data, error } = await query;

    if (error) {
      logger.warn('VinAPI', 'listVehicleProducts with join failed, retrying flat select', error);
      let flatQuery = supabase.from('vehicle_products').select('*').eq('vehicle_id', vehicleId);
      if (companyId) {
        flatQuery = flatQuery.eq('company_id', companyId);
      }
      const { data: flatData, error: flatErr } = await flatQuery;
      if (flatErr) throw flatErr;
      return mapVehicleProductRows(flatData ?? []);
    }

    return mapVehicleProductRows(data ?? []);
  },

  linkVehicleProduct: async (
    payload: TableInsert<'vehicle_products'>
  ): Promise<VehicleProductLink> => {
    // PostgREST expects COLUMN names in `on_conflict` (not the constraint name).
    const { data, error } = await supabase
      .from('vehicle_products')
      .upsert(payload, { onConflict: 'vehicle_id,product_id' })
      .select()
      .single();
    if (error) throw error;
    return data as VehicleProductLink;
  },

  unlinkVehicleProduct: async (id: string) => {
    const { error } = await supabase.from('vehicle_products').delete().eq('id', id);
    if (error) throw error;
  },

  // ── part_compatibility (graph edge) ──────────────────────
  upsertPartCompatibility: async (payload: TableInsert<'part_compatibility'>) => {
    // PostgREST expects COLUMN names in `on_conflict` (not the constraint name).
    const { data, error } = await supabase
      .from('part_compatibility')
      .upsert(payload, {
        onConflict:
          'company_id,part_number,vehicle_make,vehicle_model,vehicle_year_from,vehicle_year_to',
      })
      .select()
      .single();
    if (error) throw error;
    return data;
  },

  /** Pre-save duplicate check against company inventory.
   * Strict priority: 1. part_number -> 2. alternative_number -> 3. product_name (NO SKU). */
  matchPartsAgainstInventory: async (
    companyId: string,
    parts: Array<{
      client_id: string;
      part_number: string;
      description?: string | undefined;
      alt_numbers?: string[] | undefined;
    }>
  ): Promise<PartInventoryMatch[]> => {
    if (parts.length === 0) return [];
    const { data, error } = await (
      supabase.rpc as unknown as (
        fn: string,
        args: Record<string, unknown>
      ) => Promise<{ data: unknown; error: unknown }>
    )('match_vin_parts_against_inventory', {
      p_company_id: companyId,
      p_parts: parts.map(p => ({
        client_id: p.client_id,
        part_number: p.part_number,
        description: p.description ?? null,
        alt_numbers: p.alt_numbers ?? null,
      })),
    });
    if (error) {
      logger.warn('VinAPI', 'matchPartsAgainstInventory failed', error);
      return [];
    }
    return Array.isArray(data) ? (data as PartInventoryMatch[]) : [];
  },

  /** Atomically create products + link + graph edges for extracted parts (RPC).
   * Server contract (Wave 52): deduplicates strictly by part_number -> alternative_number
   * -> product_name (NO SKU) and returns { added, existing } jsonb. */
  addPartsToInventory: async (
    companyId: string,
    vehicle: VehicleInfo,
    parts: ExtractedPart[]
  ): Promise<{ added: number; existing: number }> => {
    const { data, error } = await supabase.rpc('add_vin_parts_to_inventory', {
      p_company_id: companyId,
      p_vehicle: {
        id: vehicle.id ?? null,
        make: vehicle.make,
        model: vehicle.model ?? null,
        year: vehicle.year ?? null,
        year_start: vehicle.yearStart ?? null,
        year_end: vehicle.yearEnd ?? null,
        engine: vehicle.engine ?? null,
        body_type: vehicle.bodyType ?? null,
        drive_type: vehicle.driveType ?? null,
        fuel_type: vehicle.fuelType ?? null,
        transmission: vehicle.transmission ?? null,
        region: vehicle.region ?? null,
      },
      p_parts: parts.map(p => ({
        part_number: p.partNumber,
        description: p.description ?? null,
        manufacturer: p.manufacturer ?? null,
        source: p.source,
        sale_price: p.salePrice ?? 0,
        purchase_price: p.purchasePrice ?? 0,
        alt_numbers: [
          ...(p.oemNumbers ?? []),
          ...(p.alternatives?.map(a => a.partNumber) ?? []),
        ].filter(n => n.trim() !== ''),
      })),
    });
    if (error) throw error;
    const raw = data as { added?: number; existing?: number } | number | null;
    if (raw && typeof raw === 'object') {
      return { added: raw.added ?? 0, existing: raw.existing ?? 0 };
    }
    return { added: raw ?? 0, existing: 0 };
  },
};
