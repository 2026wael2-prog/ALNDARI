import { describe, expect, it } from 'vitest';
import { DEFAULT_ENGINE_CONFIG, type PersistedRecommendationRecord, type RawIntelligenceSnapshot } from '../../types';
import { runIntelligenceEngine } from '../intelligenceEngine';
import { runAiOrchestration } from '../orchestration/aiOrchestrationEngine';
import { runOperationalExecutionAgent } from '../agents/operationalExecutionAgent';
import { predictCroston } from '../forecastingEngine';
import { parseManagerCommand } from '../orchestration/conversationalCommandParser';
import { sanitizeExcelCellValue } from '../../../../core/utils/excelExporterBase';

const REF_DATE = new Date('2026-12-07T00:00:00Z');

describe('Council Deep Remediation Regression Suite (Wave 82)', () => {
  it('C1 & C5: keeps residual external purchase when a partial internal transfer only covers part of the shortage', () => {
    const snapshot: RawIntelligenceSnapshot = {
      generated_at: REF_DATE.toISOString(),
      lookback_days: 365,
      branches: [
        { id: 'b1', name: 'الفرع الرئيسي', code: 'MAIN', is_main: true, warehouses: [{ id: 'w1', name_ar: 'مستودع 1', is_primary: true }] },
        { id: 'b2', name: 'فرع 2', code: 'B2', is_main: false, warehouses: [{ id: 'w2', name_ar: 'مستودع 2', is_primary: true }] },
      ],
      products: [
        {
          id: 'p-partial',
          name_ar: 'فلتر زيت تويوتا',
          sku: 'OIL-001',
          part_number: '90915-YZZD2',
          brand: 'Toyota',
          unit: 'قطعة',
          min_stock_level: 5,
          cost_price: 25,
          purchase_price: 25,
          sale_price: 45,
          created_at: '2025-01-01T00:00:00Z',
          stock_by_warehouse: [
            // Branch 1 has small surplus (10 units, zero demand -> can transfer ~5-10 units)
            { warehouse_id: 'w1', warehouse_name: 'مستودع 1', branch_id: 'b1', quantity: 10, reserved_quantity: 0, damaged_quantity: 0, weighted_avg_cost: 25 },
            // Branch 2 has 0 stock and huge demand (120 units/month -> needs ~120+ units)
            { warehouse_id: 'w2', warehouse_name: 'مستودع 2', branch_id: 'b2', quantity: 0, reserved_quantity: 0, damaged_quantity: 0, weighted_avg_cost: 25 },
          ],
        },
      ],
      sales_history: [
        {
          product_id: 'p-partial',
          branch_id: 'b2',
          net_qty_7: 28,
          net_qty_30: 120,
          net_qty_90: 360,
          net_qty_180: 720,
          net_qty_365: 1440,
          net_revenue_365: 64800,
          net_cogs_365: 36000,
          sale_tx_count: 100,
          demand_days_count: 100,
          returned_qty: 0,
          last_sale_date: '2026-12-06',
          first_sale_date: '2025-12-10',
        },
      ],
      monthly_sales: Array.from({ length: 12 }, (_, i) => ({
        product_id: 'p-partial',
        branch_id: 'b2',
        month_key: `2026-${String(i + 1).padStart(2, '0')}`,
        net_qty: 120,
        net_revenue: 5400,
      })),
      supplier_history: [
        {
          product_id: 'p-partial',
          supplier_id: 'sup-1',
          prc_supplier_id: 'sup-1',
          is_procurement_registered: true,
          supplier_name: 'مورد معتمد',
          currency: 'SAR',
          purchase_tx_count: 5,
          total_qty_supplied: 500,
          avg_unit_price: 25,
          last_unit_price: 25,
          last_qty: 100,
          last_purchase_date: '2026-11-20',
          measured_lead_days: 14,
          lead_time_days: 14,
          fulfillment_rate_pct: 98,
          return_count: 0,
        },
      ],
      open_pos: [],
      pending_transfers: [],
      fitments: [],
      cross_references: [],
      stock_movements: [],
      supplier_constraints: [],
    };

    const output = runIntelligenceEngine(snapshot, DEFAULT_ENGINE_CONFIG, REF_DATE);
    expect(output.transferRecommendations.length).toBeGreaterThan(0);
    expect(output.purchaseRecommendations.length).toBeGreaterThan(0);

    const orch = runAiOrchestration(output, 'comp-1', []);
    const transferDecisions = orch.decisions.filter(d => d.recType === 'transfer' && d.productId === 'p-partial');
    const purchaseDecisions = orch.decisions.filter(d => d.recType === 'purchase' && d.productId === 'p-partial');
    expect(transferDecisions.length).toBeGreaterThan(0);
    // Must NOT be suppressed when internal transfer only partially covers shortage
    expect(purchaseDecisions.length).toBe(1);
    expect(purchaseDecisions[0]!.agentOpinions?.some(o => o.agentId === 'branch_transfer')).toBe(true);
  });

  it('C2 & C3: operationalExecutionAgent never resurrects conflictBlocked decisions and ignores stale >14d history', () => {
    const blockedDecision = {
      decisionId: 'po_p1',
      idempotencyKey: 'k1',
      agentId: 'procurement_optimization' as const,
      recType: 'purchase' as const,
      companyScope: 'c1',
      branchScope: 'all',
      productId: 'p1',
      productName: 'قطعة 1',
      supplierId: 'sup-1',
      supplierName: 'مورد',
      supportingSourceData: {},
      calculationMethodology: '',
      expectedFinancialImpact: 500,
      confidenceScore: 90,
      dataQualityFlags: { availabilityDataLimited: false, stockAgeEstimated: false, reliabilityDataLimited: false, historicalStockoutLimited: false },
      riskLevel: 'high' as const,
      recommendedAction: 'شراء',
      approvalRequired: true,
      lifecycleState: 'cancelled' as const,
      conflictBlocked: true,
      executionStatus: 'not_executed' as const,
      outcomeVerification: { verified: false, verifiedAt: null, notes: '' },
    };

    const activeDecision = { ...blockedDecision, decisionId: 'po_p2', productId: 'p2', conflictBlocked: false, lifecycleState: 'awaiting_approval' as const };

    const history: PersistedRecommendationRecord[] = [
      {
        id: 'h-recent-blocked',
        rec_type: 'purchase',
        product_id: 'p1',
        recommended_qty: 10,
        approved_qty: 10,
        status: 'executed',
        linked_po_id: 'po-old-1',
        created_at: '2026-12-05T00:00:00Z',
        decided_at: '2026-12-05T00:00:00Z',
      },
      {
        id: 'h-stale-p2',
        rec_type: 'purchase',
        product_id: 'p2',
        recommended_qty: 10,
        approved_qty: 10,
        status: 'executed',
        linked_po_id: 'po-ancient',
        created_at: '2026-06-01T00:00:00Z',
        decided_at: '2026-06-01T00:00:00Z',
      },
    ];

    const { reconciled } = runOperationalExecutionAgent([blockedDecision, activeDecision], history, REF_DATE, 14);
    expect(reconciled[0]!.lifecycleState).toBe('cancelled'); // Never resurrected!
    expect(reconciled[1]!.lifecycleState).toBe('awaiting_approval'); // Stale 6-month-old PO ignored!
  });

  it('H2: predictCroston decays forecast on long trailing zero-demand tail', () => {
    const dyingSeries = [20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    const forecast = predictCroston(dyingSeries);
    expect(forecast).toBeLessThan(3); // Previously returned 20!
  });

  it('H4 & H5: branchMetricsBuilder uses quantity-weighted WAC across warehouses and deterministic referenceDate', () => {
    const snapshot: RawIntelligenceSnapshot = {
      generated_at: REF_DATE.toISOString(),
      lookback_days: 365,
      branches: [{ id: 'b1', name: 'الفرع 1', code: 'B1', is_main: true, warehouses: [] }],
      products: [
        {
          id: 'p-wac',
          name_ar: 'مساعد أمامي',
          sku: 'SHK-1',
          part_number: '48510-1',
          brand: 'KYB',
          min_stock_level: 2,
          cost_price: 50,
          purchase_price: 50,
          sale_price: 100,
          created_at: '2026-12-01T00:00:00Z',
          stock_by_warehouse: [
            { warehouse_id: 'w1', warehouse_name: 'م1', branch_id: 'b1', quantity: 1, reserved_quantity: -5, damaged_quantity: 0, weighted_avg_cost: 500 },
            { warehouse_id: 'w2', warehouse_name: 'م2', branch_id: 'b1', quantity: 99, reserved_quantity: 0, damaged_quantity: 0, weighted_avg_cost: 50 },
          ],
        },
      ],
      sales_history: [],
      monthly_sales: [],
      supplier_history: [],
      open_pos: [],
      pending_transfers: [],
      fitments: [],
      cross_references: [],
      stock_movements: [],
      supplier_constraints: [],
    };
    const out = runIntelligenceEngine(snapshot, DEFAULT_ENGINE_CONFIG, REF_DATE);
    const bm = out.products[0]!.branchMetrics[0]!;
    // Weighted avg cost = (1*500 + 99*50) / 100 = 54.5 -> stockValue = 100 * 54.5 = 5450 (previously 50,000!)
    expect(bm.stockValue).toBeCloseTo(5450, 1);
    // Negative reserved_quantity (-5) clamped to 0, so available <= physical (100)
    expect(bm.availableStock).toBe(100);
    expect(bm.stockAgeDays).toBe(6); // Deterministic vs REF_DATE (Dec 7 - Dec 1 = 6)
  });

  it('M8: conversationalCommandParser does not hijack "toyota sport" into Purchase Summary', () => {
    const snapshot: RawIntelligenceSnapshot = {
      generated_at: REF_DATE.toISOString(),
      lookback_days: 365,
      branches: [{ id: 'b1', name: 'الفرع 1', code: 'B1', is_main: true, warehouses: [] }],
      products: [
        {
          id: 'p-sport',
          name_ar: 'Toyota Sport Filter',
          sku: 'SPT-1',
          part_number: 'SPT-99',
          brand: 'Toyota',
          min_stock_level: 1,
          cost_price: 20,
          purchase_price: 20,
          sale_price: 40,
          created_at: '2026-01-01T00:00:00Z',
          stock_by_warehouse: [{ warehouse_id: 'w1', warehouse_name: 'م1', branch_id: 'b1', quantity: 5, weighted_avg_cost: 20 }],
        },
      ],
      sales_history: [],
      monthly_sales: [],
      supplier_history: [],
      open_pos: [],
      pending_transfers: [],
      fitments: [],
      cross_references: [],
      stock_movements: [],
      supplier_constraints: [],
    };
    const out = runIntelligenceEngine(snapshot, DEFAULT_ENGINE_CONFIG, REF_DATE);
    const orch = runAiOrchestration(out, 'c1', []);
    const reply = parseManagerCommand('toyota sport', out, orch);
    expect(reply.answer).toContain('Toyota Sport Filter');
    expect(reply.suggestedTab).toBe('top_moving');
  });

  it('P2 Security: sanitizeExcelCellValue neutralizes Excel/DDE formula injection payloads', () => {
    expect(sanitizeExcelCellValue('=HYPERLINK("https://evil.test","x")')).toBe('\'=HYPERLINK("https://evil.test","x")');
    expect(sanitizeExcelCellValue('+CMD|\' /C calc\'!A0')).toBe('\'+CMD|\' /C calc\'!A0');
    expect(sanitizeExcelCellValue('-2+3')).toBe('\'-2+3');
    expect(sanitizeExcelCellValue('@SUM(A1:A10)')).toBe('\'@SUM(A1:A10)');
    expect(sanitizeExcelCellValue('فلتر زيت تويوتا')).toBe('فلتر زيت تويوتا');
    expect(sanitizeExcelCellValue(123.45)).toBe(123.45);
  });
});
