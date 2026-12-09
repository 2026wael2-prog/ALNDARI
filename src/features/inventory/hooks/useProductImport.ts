import { useQueryClient } from '@tanstack/react-query';
import { useProductMutations } from './useProducts';
import { useCurrencies } from '../../settings/hooks';
import { useFeedbackStore } from '../../feedback/store';
import { useAuthStore } from '../../auth/store';
import { inventoryService } from '../service';
import type { Product } from '../types';
import { logger } from '../../../core/utils/logger';
import {
  resolveAutoExchangeRate,
  toBaseCurrency,
} from '../../../core/utils/currencyUtils';
import { invalidateByPreset } from '../../../lib/invalidation';

interface SmartImportItemInput {
  name?: string;
  partNumber?: string;
  part_number?: string;
  brand?: string;
  quantity?: number | string;
  stock_quantity?: number | string;
  unitPrice?: number | string;
  cost_price?: number | string;
  warehouse_id?: string;
  matchedProductId?: string | null;
}

export const useProductImport = (products: Product[]) => {
  const { saveProduct } = useProductMutations();
  const { currencies, rates } = useCurrencies();
  const { showToast } = useFeedbackStore();
  const { user } = useAuthStore();
  const queryClient = useQueryClient();

  const handleSmartImportConfirm = async (data: {
    items: SmartImportItemInput[];
    currency?: string;
    warehouseId?: string;
  }) => {
    const { items, currency, warehouseId } = data;
    const currencyCode = (currency || 'SAR').toUpperCase().trim();
    try {
      let createdCount = 0;
      let updatedStockCount = 0;

      const resolvedRate =
        currencyCode === 'SAR'
          ? 1
          : resolveAutoExchangeRate(
              currencyCode,
              rates.data ?? [],
              currencies.data as
                | Array<{ code: string; exchange_operator?: 'multiply' | 'divide' }>
                | undefined
            );

      const stockAdjustmentsMap = new Map<
        string,
        { product_id: string; warehouse_id: string; quantity: number }
      >();

      for (const item of items) {
        const cleanName = (item.name || '').trim();
        const targetWarehouseId = (item.warehouse_id || warehouseId || '').trim();
        const importQty = Math.max(0, Number(item.stock_quantity ?? item.quantity) || 0);

        // 1. Existing matched product: accumulate target stock in the selected warehouse
        if (item.matchedProductId) {
          if (importQty > 0 && targetWarehouseId && user?.company_id) {
            const matchedProd = products.find(p => p.id === item.matchedProductId);
            const currentWhQty =
              matchedProd?.warehouse_distribution?.find(
                w => w.warehouse_id === targetWarehouseId
              )?.quantity ?? 0;
            const key = `${item.matchedProductId}:${targetWarehouseId}`;
            const prev = stockAdjustmentsMap.get(key);
            stockAdjustmentsMap.set(key, {
              product_id: item.matchedProductId,
              warehouse_id: targetWarehouseId,
              quantity: (prev ? prev.quantity : Number(currentWhQty) || 0) + importQty,
            });
          }
          continue;
        }

        if (!cleanName) continue;

        const isDuplicate = products.some(
          p => p.name.trim().toLowerCase() === cleanName.toLowerCase()
        );
        if (isDuplicate) {
          logger.warn('useProductImport', `Skipping duplicate product: ${cleanName}`);
          continue;
        }

        const rawCost = Math.max(0, Number(item.cost_price ?? item.unitPrice) || 0);
        const convertedCost =
          currencyCode === 'SAR' || rawCost === 0
            ? rawCost
            : toBaseCurrency({
                amount: rawCost,
                currency_code: currencyCode,
                exchange_rate: resolvedRate,
              });

        await saveProduct({
          data: {
            name: cleanName,
            part_number: item.partNumber || item.part_number || '',
            brand: item.brand || '',
            stock_quantity: importQty,
            cost_price: Number(convertedCost.toFixed(4)),
            selling_price: Number((convertedCost * 1.3).toFixed(2)),
            category: 'عام',
            unit: 'piece',
            min_stock_level: 5,
            sku: `AZ-${crypto.randomUUID().replace(/-/g, '').slice(0, 8).toUpperCase()}`,
            ...(targetWarehouseId ? { warehouse_id: targetWarehouseId } : {}),
          },
        });
        createdCount++;
      }

      if (stockAdjustmentsMap.size > 0 && user?.company_id) {
        const batch = Array.from(stockAdjustmentsMap.values());
        await inventoryService.quickAdjustStock(user.company_id, batch, user.id);
        updatedStockCount = batch.length;
        invalidateByPreset(queryClient, 'inventory');
      }

      showToast(
        `تم استيراد ${createdCount} صنف جديد وتحديث كميات ${updatedStockCount} صنف مطابق${
          currencyCode !== 'SAR' ? ` (بسعر صرف ${resolvedRate})` : ''
        }`,
        'success'
      );
      return true;
    } catch (err) {
      logger.error('useProductImport', 'Smart import failed', err);
      showToast('حدث خطأ أثناء حفظ بعض الأصناف المستوردة', 'error');
      return false;
    }
  };

  return { handleSmartImportConfirm };
};
