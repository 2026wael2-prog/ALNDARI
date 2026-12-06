#!/usr/bin/env node
/**
 * Layer-boundary guard (AGENTS.md / .clinerules — MANDATORY architecture):
 *
 *   Component → Hook → Service → API → Supabase
 *
 * React components (.tsx) must NEVER import the Supabase runtime client
 * directly — data access belongs in feature services/APIs so RLS scoping,
 * error parsing and testing stay in one layer.
 *
 * Config-only imports (e.g. `isSupabaseConfigured` in src/index.tsx) are
 * allowed: only the runtime client binding `supabase` is flagged.
 *
 * Usage: node scripts/check-layer-boundaries.mjs
 * Exit codes: 0 = clean, 1 = violations found.
 */
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const SRC_ROOT = join(fileURLToPath(new URL('.', import.meta.url)), '..', 'src');
const violations = [];

/** Matches named imports from any module path ending in `supabaseClient`. */
const NAMED_IMPORT_RE = /import\s+(?:type\s+)?\{([^}]*)\}\s*from\s*['"][^'"]*supabaseClient['"]/g;
/** Matches default imports: `import supabase from '...supabaseClient'`. */
const DEFAULT_IMPORT_RE = /import\s+(\w+)\s+from\s*['"][^'"]*supabaseClient['"]/g;

/** A named binding is a violation when it exposes the runtime client itself. */
function clauseExposesClient(clause) {
  return clause
    .split(',')
    .map(part =>
      part
        .trim()
        .replace(/^type\s+/, '')
        .split(/\s+as\s+/)[0]
        .trim()
    )
    .some(name => name === 'supabase');
}

function* walk(dir) {
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry);
    if (statSync(full).isDirectory()) {
      yield* walk(full);
    } else if (full.endsWith('.tsx') || (full.endsWith('.ts') && !full.endsWith('.test.ts'))) {
      yield full;
    }
  }
}

/**
 * Frozen legacy hooks that currently import supabaseClient directly.
 * Zero new hooks may be added here; migrate existing entries out over time.
 */
const LEGACY_HOOK_SUPABASE_ALLOWLIST = new Set([
  'src/core/hooks/usePermission.ts',
  'src/core/hooks/usePlatformFeatureFlags.ts',
  'src/features/chat/hooks/useChatPresence.ts',
  'src/features/chat/hooks/useChatRealtime.ts',
  'src/features/inventory/hooks/useBranchTransferSubscription.ts',
  'src/features/inventory/hooks/useExcelImport.ts',
  'src/features/inventory/hooks/useStockAudit.ts',
  'src/features/inventory/hooks/useStockTransferRequests.ts',
  'src/features/parties/hooks/useCustomerCreditAnalytics.ts',
  'src/features/parties/hooks/useStatementBatchDetails.ts',
  'src/features/reports/hooks/useReturnsReport.ts',
  'src/features/sales/hooks/useCustomerCreditAlert.ts',
  'src/features/sales/hooks/useProductSelectionTable.ts',
  'src/features/sales/hooks/useRelatedProducts.ts',
  'src/features/sales/hooks/useSalesReturns.ts',
  'src/features/settings/hooks/useBackupManager.ts',
  'src/lib/hooks/useRealtimeSync.ts',
]);

for (const file of walk(SRC_ROOT)) {
  const relPath = relative(process.cwd(), file).split(sep).join('/');
  const isTsxComponent = relPath.endsWith('.tsx');
  const isHookFile = /(^|\/)hooks\/[^/]+\.ts$/.test(relPath);

  if (!isTsxComponent && !isHookFile) continue;
  if (isHookFile && LEGACY_HOOK_SUPABASE_ALLOWLIST.has(relPath)) continue;

  const source = readFileSync(file, 'utf8');

  for (const match of source.matchAll(NAMED_IMPORT_RE)) {
    if (clauseExposesClient(match[1])) {
      const line = source.slice(0, match.index).split('\n').length;
      violations.push(`${relPath}:${line} → ${match[0].trim()}`);
    }
  }

  for (const match of source.matchAll(DEFAULT_IMPORT_RE)) {
    if (match[1] === 'supabase') {
      const line = source.slice(0, match.index).split('\n').length;
      violations.push(`${relPath}:${line} → ${match[0].trim()}`);
    }
  }
}

if (violations.length > 0) {
  console.error(
    '❌ Layer-boundary violations — .tsx components and non-allowlisted hooks/*.ts must not import the Supabase runtime client:\n'
  );
  for (const v of violations) console.error(`  ${v}`);
  console.error(
    '\nMove these calls into a feature service (Component → Hook → Service → API → Supabase).'
  );
  process.exit(1);
}

console.log('✅ Layer boundaries clean — no direct Supabase client imports in .tsx components or new hooks.');
