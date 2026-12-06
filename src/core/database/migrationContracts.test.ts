import fs from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';

const migrationsDir = path.resolve(process.cwd(), 'supabase/migrations');

describe('Wave 41 & Wave 42 SQL Migration Contracts', () => {
  const wave41Path = path.join(
    migrationsDir,
    '20261126170000_wave41_remediate_rpc_overloads_bond_accounting_and_branch_isolation.sql'
  );
  const wave42Path = path.join(
    migrationsDir,
    '20261126173000_wave42_db_indexes_dedup_precision_and_search_optimization.sql'
  );

  it('Wave 41 drops colliding RPC overloads and avoids brittle pg_get_functiondef patching', () => {
    const sql = fs.readFileSync(wave41Path, 'utf8');
    const executableSql = sql
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    // DB-09: never patch functions dynamically via string replace on pg_get_functiondef
    expect(executableSql).not.toMatch(/pg_get_functiondef/i);

    // DB-01..DB-06: colliding overloads are explicitly dropped
    expect(sql).toMatch(/DROP FUNCTION IF EXISTS public\.create_financial_bond\(/i);
    expect(sql).toMatch(/DROP FUNCTION IF EXISTS public\.post_manual_journal\(/i);
    expect(sql).toMatch(/DROP FUNCTION IF EXISTS public\.report_account_balances\(uuid,\s*uuid,\s*date\)/i);
    expect(sql).toMatch(/DROP FUNCTION IF EXISTS public\.generate_invoice_number\(uuid,\s*text\)/i);
    expect(sql).toMatch(/DROP FUNCTION IF EXISTS public\.get_top_selling_products\(uuid,\s*integer,\s*integer\)/i);

    // DB-06 & DB-08: branch isolation enforced via fn_resolve_authorized_branch
    const branchCalls = sql.match(/fn_resolve_authorized_branch\s*\(/g) ?? [];
    expect(branchCalls.length).toBeGreaterThanOrEqual(4);

    // DB-09: explicit canonical update_sales_invoice_v2 definition
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.update_sales_invoice_v2\(/i);
  });

  it('Wave 42 adds composite indexes, deduplicates redundant indexes, and widens FX precision', () => {
    const sql = fs.readFileSync(wave42Path, 'utf8');

    expect(sql).toMatch(/CREATE INDEX IF NOT EXISTS idx_jel_company_branch_account_active/i);
    expect(sql).toMatch(/CREATE INDEX IF NOT EXISTS idx_payments_company_ref_active/i);
    expect(sql).toMatch(/DROP INDEX IF EXISTS public\.idx_fk_invoices_company_account/i);
    expect(sql).toMatch(/ALTER COLUMN exchange_rate TYPE numeric\(19,\s*6\)/i);
    expect(sql).toMatch(/ALTER COLUMN foreign_amount TYPE numeric\(19,\s*4\)/i);
    expect(sql).toMatch(/item_agg AS \(/i);
  });

  it('Wave 49 syncs currency, exchange_rate, and totals atomically in update_sales_invoice_v2', () => {
    const wave49Path = path.join(
      migrationsDir,
      '20261128150000_wave49_fix_update_sales_invoice_currency_conversion.sql'
    );
    const sql = fs.readFileSync(wave49Path, 'utf8');
    const executableSql = sql
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    expect(executableSql).not.toMatch(/pg_get_functiondef/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.update_sales_invoice_v2\(/i);
    expect(sql).toMatch(/v_resolved_payment_account_id/);
    expect(sql).toMatch(/v_effective_due_date/);

    const step11bMatch =
      /IF v_currency <> v_old_currency[\s\S]*?UPDATE public\.invoices[\s\S]*?WHERE id = p_invoice_id;/.exec(
        sql
      );
    expect(step11bMatch).not.toBeNull();
    expect(step11bMatch?.[0]).toMatch(/total_document_amount\s*=\s*v_doc_total/);
    expect(step11bMatch?.[0]).toMatch(/total_amount\s*=\s*v_base_total/);
    expect(step11bMatch?.[0]).toMatch(/currency_code\s*=\s*v_currency/);
    expect(step11bMatch?.[0]).toMatch(/exchange_rate\s*=\s*v_eff_rate/);
  });

  it('Wave 50 adds merge_sales_invoices_v1, bulk_convert_sales_invoices_currency_v1, and get_item_movements_with_balance_v2', () => {
    const wave50Path = path.join(
      migrationsDir,
      '20261128160000_wave50_merge_invoices_bulk_currency_and_movement_refs.sql'
    );
    const sql = fs.readFileSync(wave50Path, 'utf8');
    const executableSql = sql
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    expect(executableSql).not.toMatch(/pg_get_functiondef/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.merge_sales_invoices_v1\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.bulk_convert_sales_invoices_currency_v1\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.get_item_movements_with_balance_v2\(/i);
    expect(sql).toMatch(/reference_id\s+uuid/i);
    expect(sql).toMatch(/doc_type\s+text/i);
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC,\s*anon/i);
  });

  it('Wave 51 adds fn_merge_duplicate_product_v2 and fn_search_products_for_manual_merge_v1', () => {
    const wave51Path = path.join(
      migrationsDir,
      '20261129010000_wave51_product_merge_audit_and_manual_search.sql'
    );
    const sql = fs.readFileSync(wave51Path, 'utf8');
    const executableSql = sql
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    expect(executableSql).not.toMatch(/pg_get_functiondef/i);
    expect(sql).toMatch(/CREATE INDEX IF NOT EXISTS idx_products_size_trgm/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_merge_duplicate_product_v2\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_search_products_for_manual_merge_v1\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_find_duplicate_products_by_part_brand\(/i);
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC,\s*anon/i);
  });

  it('keeps supabase/migrations strictly free of non-SQL documentation files', () => {
    const nonSqlFiles = fs
      .readdirSync(migrationsDir, { withFileTypes: true })
      .filter(entry => entry.isFile() && !entry.name.endsWith('.sql'))
      .map(entry => entry.name);

    expect(nonSqlFiles).toEqual([]);
  });

  it('Wave 64 preserves original JE status=posted with reversed_by_je_id, fixes FX COGS, merge, void, and atomic CRUD RPCs', () => {
    const wave64Path = path.join(
      migrationsDir,
      '20261205000001_wave64_fix_reversals_edits_cogs_and_fx.sql'
    );
    const sql = fs.readFileSync(wave64Path, 'utf8');
    const executableSql = sql
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    expect(executableSql).not.toMatch(/pg_get_functiondef/i);

    // C1: reversed_by_je_id linkage while keeping original JE status = 'posted'
    expect(sql).toMatch(/ADD COLUMN IF NOT EXISTS reversed_by_je_id uuid/i);
    expect(sql).toMatch(/AND reversed_by_je_id IS NULL/i);
    expect(sql).toMatch(/SET reversed_by_je_id = v_new_je_id/i);
    expect(executableSql).not.toMatch(/UPDATE public\.journal_entries\s+SET status = 'reversed'/i);

    // C2: reference_type + un-reversed scoping in bond & invoice auto-post triggers
    expect(sql).toMatch(/je\.reference_type = ANY\(v_bond_ref_types\)/);
    expect(sql).toMatch(/je\.reference_type = ANY\(v_invoice_ref_types\)/);

    // C3: base-currency invoice_items.cost_price is NOT multiplied by FX rate again
    expect(sql).toMatch(/v_total_cogs := ROUND\(v_raw_cogs,\s*4\)/i);
    expect(executableSql).not.toMatch(/v_raw_cogs\s*\*\s*v_eff_rate/i);

    // C4 & H1: merge_sales_invoices_v1 uses fn_reverse_journal_entries & fn_resolve_currency_eff_rate
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_resolve_currency_eff_rate\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.merge_sales_invoices_v1\(/i);
    expect(sql).toMatch(/'sales_invoice_merge_reversal'/);

    // H2: void_invoice preserves multi-invoice bonds with remaining active allocations
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.void_invoice\(/i);
    expect(sql).toMatch(/NOT EXISTS \(\s*SELECT 1\s+FROM public\.payment_allocations pa2/i);

    // M1 & Atomic CRUD RPCs
    expect(sql).toMatch(/party_id_non_arap_account/);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.delete_product_safe\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.create_purchase_quotation_v1\(/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.create_branch_with_default_warehouse\(/i);
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC,\s*anon/i);
  });

  it('Wave 65 hardens daily reconciliation branch IDOR, Wave 48 RLS/delta cost masking, push endpoint check, search_path, and anon revocations', () => {
    const wave65Path = path.join(
      process.cwd(),
      'supabase',
      'migrations',
      '20261205000002_wave65_security_rls_branch_idor_and_push_guard.sql'
    );
    const sql = fs.readFileSync(wave65Path, 'utf8');
    const executableSql = sql
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    expect(executableSql).not.toMatch(/pg_get_functiondef/i);

    // Daily reconciliation branch IDOR resolution
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.get_daily_drawer_summary\([\s\S]*?fn_resolve_authorized_branch\(p_company_id,\s*p_branch_id\)/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.commit_daily_reconciliation\([\s\S]*?fn_resolve_authorized_branch\(p_company_id,\s*p_branch_id\)/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.record_quick_drawer_expense\([\s\S]*?fn_resolve_authorized_branch\(p_company_id,\s*p_branch_id\)/i);

    // Wave 48 RLS explicit TO authenticated + delta cost masking + party branch isolation
    expect(sql).toMatch(/CREATE POLICY system_backup_runs_select_policy[\s\S]*?TO authenticated/i);
    expect(sql).toMatch(/CREATE POLICY branch_edge_nodes_write_policy[\s\S]*?TO authenticated[\s\S]*?role IN \('owner',\s*'admin',\s*'manager'\)/i);
    expect(sql).toMatch(/v_can_view_cost boolean := false;/i);
    expect(sql).toMatch(/CASE WHEN v_can_view_cost THEN COALESCE\(p\.cost_price, 0\) ELSE 0 END AS cost_price/i);
    expect(sql).toMatch(/pt\.type = 'supplier' OR pt\.branch_id = p_branch_id/i);

    // Trusted push endpoint constraint NOT VALID & honeypot search_path
    expect(sql).toMatch(/chk_push_subscriptions_trusted_https_endpoint[\s\S]*?NOT VALID/i);
    expect(sql).toMatch(/CREATE OR REPLACE FUNCTION public\.honeypot_alert\(\)[\s\S]*?SET search_path TO 'public', 'pg_temp'/i);

    // Revoke anon execute grants on security-sensitive RPCs
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION public\.resolve_vehicle_from_vin\(text\) FROM PUBLIC, anon/i);
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION public\.report_debts\(uuid, uuid\) FROM PUBLIC, anon/i);
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION public\.get_user_supplier_id\(uuid\) FROM PUBLIC, anon/i);
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION public\.is_valid_branch\(uuid, uuid\) FROM PUBLIC, anon/i);
  });

  it('Wave 66 & Wave 67 enforce forensic accounting, FX guards, branch party entities, fiscal periods, single-post expenses, security_invoker views & RLS', () => {
    const wave66Path = path.join(
      process.cwd(),
      'supabase',
      'migrations',
      '20261205000003_wave66_forensic_accounting_fx_branch_hardening.sql'
    );
    const wave67Path = path.join(
      process.cwd(),
      'supabase',
      'migrations',
      '20261205000004_wave67_security_rls_and_reporting_remediation.sql'
    );
    const sql66 = fs.readFileSync(wave66Path, 'utf8');
    const sql67 = fs.readFileSync(wave67Path, 'utf8');

    expect(sql66).not.toMatch(/pg_get_functiondef/i);
    expect(sql67).not.toMatch(/pg_get_functiondef/i);

    // Wave 66: FX, COGS, Single-post Expense, Party Entities, Fiscal Periods, Bonds/Returns, Opening Balance RPC
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_validate_currency_rate\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_guard_currency_inversion\(/i);
    expect(sql66).toMatch(/cost_currency_mismatch/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_auto_post_expense_journal\(\)/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.commit_expense_v2\(/i);
    expect(sql66).toMatch(/CREATE TABLE IF NOT EXISTS public\.party_entities/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_create_party_branch_identity\(/i);
    expect(sql66).toMatch(/CREATE TABLE IF NOT EXISTS public\.fiscal_periods/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_assert_open_accounting_period\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_close_fiscal_year\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.upsert_party_opening_balance_v1\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.process_sales_return\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.commit_purchase_return\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.create_financial_bond\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_revalue_foreign_currency\(/i);
    expect(sql66).toMatch(/CREATE OR REPLACE FUNCTION public\.get_currency_diffs_report\(/i);

    // Wave 67: Security revocations, sync_* RLS, security_invoker views, search_path, Trial Balance / Cash Flow / Liquidity
    expect(sql67).toMatch(/has_function_privilege\('anon',\s*p\.oid,\s*'EXECUTE'\)[\s\S]*REVOKE ALL ON FUNCTION %s FROM PUBLIC,\s*anon/i);
    expect(sql67).toMatch(/REVOKE ALL ON FUNCTION public\.update_sales_invoice_v2[\s\S]*FROM PUBLIC,\s*anon/i);
    expect(sql67).toMatch(/ENABLE ROW LEVEL SECURITY/i);
    expect(sql67).toMatch(/security_invoker\s*=\s*true/i);
    expect(sql67).toMatch(/CREATE OR REPLACE FUNCTION public\.update_sales_invoice_v2\(/i);
    expect(sql67).toMatch(/CREATE OR REPLACE FUNCTION public\.report_trial_balance\(/i);
    expect(sql67).toMatch(/CREATE OR REPLACE FUNCTION public\.report_cash_flow\(/i);
    expect(sql67).toMatch(/CREATE OR REPLACE FUNCTION public\.get_cash_liquidity\(/i);
    expect(sql67).toMatch(/CREATE OR REPLACE FUNCTION public\.get_monthly_performance\(/i);
    expect(sql67).toMatch(/CREATE OR REPLACE FUNCTION public\.get_dashboard_summary\(/i);

    const wave68Path = path.join(
      process.cwd(),
      'supabase',
      'migrations',
      '20261206000001_wave68_branch_idor_party_backfill_and_subledger_parity.sql'
    );
    const sql68 = fs.readFileSync(wave68Path, 'utf8');
    expect(sql68).not.toMatch(/pg_get_functiondef/i);
    expect(sql68).toMatch(/pg_advisory_xact_lock\(hashtext\('party_branch_uniq:'/i);
    expect(sql68).toMatch(/a\.code LIKE '1150%'/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.void_invoice\(p_invoice_id uuid\)[\s\S]*fn_assert_branch_access/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.void_expense\(p_expense_id uuid\)[\s\S]*fn_assert_branch_access/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.update_sales_invoice_v2\([\s\S]*Check EXISTING invoice branch access BEFORE coalescing/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.commit_purchase_return\([\s\S]*branch_isolation_violation/i);
    expect(sql68).toMatch(/branch_treasury_violation/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.get_statement_transaction_details\(/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.get_branch_mirror_delta\([\s\S]*fn_canonical_party_currency_balances/i);
    expect(sql68).toMatch(/CREATE OR REPLACE VIEW public\.account_balances\s+WITH \(security_invoker = true\)/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.get_customer_credit_analytics_v1\([\s\S]*'sale_return'/i);
    expect(sql68).toMatch(/CREATE OR REPLACE FUNCTION public\.audit_accounting_consistency\([\s\S]*gl_control_accounts/i);
  });

  it('Wave 69 remediates sync_* tenant RLS, FX quote normalization, Trial Balance FY closing parity, update_purchase_invoice_v2, void_bond IDOR, and single-signature reconciliation RPCs', () => {
    const wave69Path = path.join(
      migrationsDir,
      '20261206000002_wave69_forensic_remediation.sql'
    );
    const sql69 = fs.readFileSync(wave69Path, 'utf8');
    const executableSql69 = sql69
      .split(/\r?\n/)
      .filter(line => !line.trim().startsWith('--'))
      .join('\n');

    expect(executableSql69).not.toMatch(/pg_get_functiondef/i);

    // 1. Tenant-scoped RLS on sync_* tables (no open USING (true))
    expect(sql69).toMatch(/allow_service_and_owner_%s[\s\S]*ucr\.company_id = %I\.company_id/i);
    expect(executableSql69).not.toMatch(/USING\s*\(\s*true\s*\)/i);

    // 2. FX market quote normalization + fn_to_base_amount conversion
    expect(sql69).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_validate_currency_rate\([\s\S]*fn_resolve_currency_eff_rate/i);
    expect(sql69).toMatch(/\[currency_inversion\]/i);

    // 3. Trial Balance excludes fiscal_year_closing across equity (3200) as well
    expect(sql69).toMatch(/CREATE OR REPLACE FUNCTION public\.report_trial_balance\([\s\S]*'fiscal_year_closing'/i);

    // 4. Canonical 12-arg update_purchase_invoice_v2 + anon revocation
    expect(sql69).toMatch(/CREATE OR REPLACE FUNCTION public\.update_purchase_invoice_v2\(/i);
    expect(sql69).toMatch(/REVOKE ALL ON FUNCTION public\.update_purchase_invoice_v2\(uuid, uuid, date, date, jsonb, text, text, text, numeric, uuid, uuid, numeric\) FROM PUBLIC, anon/i);

    // 5. void_bond enforces company, branch, and open accounting period checks + 'receipt' ref_type
    expect(sql69).toMatch(/CREATE OR REPLACE FUNCTION public\.void_bond\([\s\S]*fn_assert_branch_access/i);
    expect(sql69).toMatch(/CREATE OR REPLACE FUNCTION public\.void_bond\([\s\S]*fn_assert_open_accounting_period/i);

    // 6. Duplicate reconciliation RPC overloads dropped in favor of single DEFAULT-backed signatures
    expect(sql69).toMatch(/DROP FUNCTION IF EXISTS public\.commit_daily_reconciliation\(uuid, date, uuid, numeric, numeric, jsonb, numeric, numeric, numeric, text, text\)/i);
    expect(sql69).toMatch(/DROP FUNCTION IF EXISTS public\.record_quick_drawer_expense\(uuid, numeric, text, uuid, date\)/i);
  });

  it('Wave 70 enforces Security Advisors zero-ERROR, drops colliding SQL overloads, and adds non-destructive product anti-duplication guard', () => {
    const sql70a = fs.readFileSync(
      path.join(migrationsDir, '20261206100001_wave70a_sync_live_debt_json_and_security_advisors.sql'),
      'utf8'
    );
    const sql70b = fs.readFileSync(
      path.join(migrationsDir, '20261206100002_wave70b_drop_sql_overloads_and_duplicate_triggers.sql'),
      'utf8'
    );
    const sql70c = fs.readFileSync(
      path.join(migrationsDir, '20261206100003_wave70c_product_anti_duplication_guard.sql'),
      'utf8'
    );

    // Wave 70A: RLS on sync_* + security_invoker views + anon revokes + search_path pinning
    expect(sql70a).toMatch(/ENABLE ROW LEVEL SECURITY/i);
    expect(sql70a).toMatch(/security_invoker\s*=\s*true/i);
    expect(sql70a).toMatch(/REVOKE EXECUTE ON FUNCTION/i);
    expect(sql70a).toMatch(/party_balances_by_currency/i);

    // Wave 70B: Self-contained 4-arg fn_to_base_amount + drop colliding overloads + drop duplicate trigger
    expect(sql70b).toMatch(/DROP FUNCTION IF EXISTS public\.fn_to_base_amount\(text, numeric, numeric\)/i);
    expect(sql70b).toMatch(/DROP FUNCTION IF EXISTS public\.report_debts\(uuid\)/i);
    expect(sql70b).toMatch(/DROP FUNCTION IF EXISTS public\.report_cash_flow\(uuid, date, date\)/i);
    expect(sql70b).toMatch(/DROP FUNCTION IF EXISTS public\.report_balance_sheet\(uuid, date\)/i);
    expect(sql70b).toMatch(/DROP FUNCTION IF EXISTS public\.get_bonds_stats\(uuid, uuid\)/i);
    expect(sql70b).toMatch(/DROP FUNCTION IF EXISTS public\.get_expense_stats\(uuid\)/i);
    expect(sql70b).toMatch(/DROP TRIGGER IF EXISTS trg_prevent_credit_sale_general_customer ON public\.invoices/i);

    // Wave 70C: Non-destructive product anti-duplication guard (advisory lock + 23505 + merge exemption)
    expect(sql70c).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_guard_product_duplicates\(/i);
    expect(sql70c).toMatch(/pg_advisory_xact_lock/i);
    expect(sql70c).toMatch(/app\.merging_product/i);
    expect(sql70c).toMatch(/ERRCODE = '23505'/i);
    expect(sql70c).toMatch(/trg_products_prevent_new_duplicates/i);
  });

  it('Wave 71 enforces zero-inventory service items, cash sales return paid_amount parity, and idempotency keys across purchase/return RPCs', () => {
    const sql71 = fs.readFileSync(
      path.join(migrationsDir, '20261206110001_wave71_service_items_return_cash_and_idempotency.sql'),
      'utf8'
    );

    // 1. Operational service catalog items (item_type = 'service', zero inventory)
    expect(sql71).toMatch(/SRV-CASH-ADV/);
    expect(sql71).toMatch(/SRV-CASH-HAND/);
    expect(sql71).toMatch(/IF v_item_type <> 'service' THEN/i);

    // 2. Cash sales return sets paid_amount = v_base_total and status = 'paid'
    expect(sql71).toMatch(/v_final_status := 'paid'/i);
    expect(sql71).toMatch(/v_final_paid\s*:=\s*v_base_total/i);

    // 3. Old signatures dropped & p_idempotency_key added with anon revoked
    expect(sql71).toMatch(/DROP FUNCTION IF EXISTS public\.process_sales_return\(uuid, uuid, text, jsonb, text, text, text, date, text, numeric, uuid, uuid\)/i);
    expect(sql71).toMatch(/DROP FUNCTION IF EXISTS public\.commit_purchase_invoice\(uuid, uuid, uuid, jsonb, numeric, text, date, text, uuid, text, text, uuid, date, numeric\)/i);
    expect(sql71).toMatch(/DROP FUNCTION IF EXISTS public\.commit_purchase_return\(uuid, uuid, uuid, jsonb, text, text, numeric, uuid, text, uuid\)/i);
    expect(sql71).toMatch(/REVOKE ALL ON FUNCTION public\.process_sales_return\([^)]*text\) FROM PUBLIC, anon/i);
    expect(sql71).toMatch(/REVOKE ALL ON FUNCTION public\.commit_purchase_invoice\([^)]*text\) FROM PUBLIC, anon/i);
    expect(sql71).toMatch(/REVOKE ALL ON FUNCTION public\.commit_purchase_return\([^)]*text\) FROM PUBLIC, anon/i);
  });

  it('Wave 72 provides batched audit_logs archival RPC with admin guard and anon revoked', () => {
    const sql72 = fs.readFileSync(
      path.join(migrationsDir, '20261206120001_wave72_audit_logs_archival_rpc.sql'),
      'utf8'
    );
    expect(sql72).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_archive_old_audit_logs\(/i);
    expect(sql72).toMatch(/FOR UPDATE SKIP LOCKED/i);
    expect(sql72).toMatch(/REVOKE ALL ON FUNCTION public\.fn_archive_old_audit_logs\(integer, integer\) FROM PUBLIC, anon/i);
  });

  it('Wave 75 enforces strict treasury-currency coupling, B1 carryforward parity, poisoned WAC cleanup, RLS on product_efa_map, and safe party merge', () => {
    const sql75a = fs.readFileSync(
      path.join(migrationsDir, '20261206150001_wave75a_data_and_b1_carryforward_fix.sql'),
      'utf8'
    );
    const sql75b = fs.readFileSync(
      path.join(migrationsDir, '20261206150002_wave75b_product_efa_map_rls.sql'),
      'utf8'
    );
    const sql75c = fs.readFileSync(
      path.join(migrationsDir, '20261206150003_wave75c_rpc_currency_treasury_and_party_hardening.sql'),
      'utf8'
    );

    expect(sql75a).toMatch(/product_cost_cleanup_backup_wave75/i);
    expect(sql75a).toMatch(/product_stock_wac_backup_wave75/i);
    expect(sql75b).toMatch(/ALTER TABLE public\.product_efa_map ENABLE ROW LEVEL SECURITY/i);
    expect(sql75c).toMatch(/DROP FUNCTION IF EXISTS public\.record_quick_drawer_expense\(uuid, numeric, text, uuid, date\)/i);
    expect(sql75c).toMatch(/CREATE OR REPLACE FUNCTION public\.fn_assert_active_currency_treasury_account\(/i);
    expect(sql75c).toMatch(/currency_cashbox_mismatch/i);
    expect(sql75c).toMatch(/REVOKE ALL ON FUNCTION public\.merge_duplicate_parties\(uuid, uuid, uuid\) FROM PUBLIC, anon/i);
    expect(sql75c).toMatch(/CREATE OR REPLACE FUNCTION public\.merge_duplicate_parties\([\s\S]*v_net_signed/i);
  });
});
