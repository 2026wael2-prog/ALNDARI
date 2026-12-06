/**
 * Charter Gate: Zero Colliding SQL Function Overloads
 *
 * Replays `CREATE [OR REPLACE] FUNCTION` and `DROP FUNCTION` statements across
 * `supabase/migrations/*.sql` in chronological order and fails if any function
 * outside the frozen legacy RLS helper allowlist ends with >1 active signature.
 */
import fs from 'node:fs';
import path from 'node:path';

const MIGRATIONS_DIR = path.resolve(process.cwd(), 'supabase', 'migrations');

// Frozen legacy RLS helper pairs (0-arg current-company wrapper + explicit p_company_id overload).
// No new functions may be added here; all financial/reporting RPCs must have exactly 1 signature.
const LEGACY_RLS_HELPER_ALLOWLIST = new Set([
  'get_user_permissions',
  'get_user_role',
  'has_permission',
  'user_can_manage_debts',
  'user_is_admin_or_manager',
]);

function normalizePgType(raw) {
  const cleaned = raw
    .replace(/--[^\n]*/g, ' ')
    .replace(/\bDEFAULT\b[\s\S]*$/i, '')
    .replace(/\b(?:IN|OUT|INOUT|VARIADIC)\b/gi, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .toLowerCase();

  if (!cleaned) return '';

  // Extract type token(s) after optional parameter name
  const tokens = cleaned.split(' ');
  let typePart = tokens.length > 1 ? tokens.slice(1).join(' ') : tokens[0];
  // Handle multi-word types when no param name was provided (e.g., "double precision", "character varying")
  if (
    cleaned === 'double precision' ||
    cleaned === 'character varying' ||
    cleaned === 'timestamp with time zone' ||
    cleaned === 'timestamp without time zone' ||
    cleaned === 'time with time zone' ||
    cleaned === 'time without time zone'
  ) {
    typePart = cleaned;
  }

  return typePart
    .replace(/\(\s*\d+(?:\s*,\s*\d+)?\s*\)/g, '')
    .replace(/^public\./, '')
    .replace(/\bint4\b|\bint\b/g, 'integer')
    .replace(/\bint8\b/g, 'bigint')
    .replace(/\bint2\b/g, 'smallint')
    .replace(/\bbool\b/g, 'boolean')
    .replace(/\bdecimal\b/g, 'numeric')
    .replace(/\bvarchar\b/g, 'character varying')
    .replace(/\btimestamptz\b/g, 'timestamp with time zone')
    .replace(/\s+/g, ' ')
    .trim();
}

function splitTopLevelCommas(str) {
  const parts = [];
  let depth = 0;
  let cur = '';
  for (let i = 0; i < str.length; i += 1) {
    const ch = str[i];
    if (ch === '(') depth += 1;
    else if (ch === ')') depth = Math.max(0, depth - 1);
    if (ch === ',' && depth === 0) {
      parts.push(cur);
      cur = '';
    } else {
      cur += ch;
    }
  }
  if (cur.trim()) parts.push(cur);
  return parts;
}

function parseSignature(rawParams) {
  const trimmed = rawParams.replace(/--[^\n]*/g, ' ').trim();
  if (!trimmed) return '()';
  const params = splitTopLevelCommas(trimmed)
    .map(p => p.trim())
    .filter(Boolean)
    // OUT parameters are not part of PostgreSQL function identity signature
    .filter(p => !/^OUT\s+/i.test(p))
    .map(normalizePgType)
    .filter(Boolean);
  return `(${params.join(', ')})`;
}

const files = fs
  .readdirSync(MIGRATIONS_DIR)
  .filter(f => f.endsWith('.sql'))
  .sort();

/** @type {Map<string, Map<string, string>>} */
const activeFunctions = new Map();

const CREATE_RE =
  /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:public\.)?([a-zA-Z_][a-zA-Z0-9_]*)\s*\(([\s\S]*?)\)\s*RETURNS\b/gi;
const DROP_RE =
  /DROP\s+FUNCTION\s+(?:IF\s+EXISTS\s+)?(?:public\.)?([a-zA-Z_][a-zA-Z0-9_]*)\s*\(([\s\S]*?)\)\s*(?:CASCADE|RESTRICT)?\s*;/gi;

for (const file of files) {
  const sql = fs.readFileSync(path.join(MIGRATIONS_DIR, file), 'utf8');

  // Collect both CREATE and DROP events with their file offset so order within a file is preserved
  const events = [];
  for (const m of sql.matchAll(CREATE_RE)) {
    events.push({ index: m.index ?? 0, kind: 'create', name: m[1].toLowerCase(), params: m[2] });
  }
  for (const m of sql.matchAll(DROP_RE)) {
    events.push({ index: m.index ?? 0, kind: 'drop', name: m[1].toLowerCase(), params: m[2] });
  }
  events.sort((a, b) => a.index - b.index);

  for (const ev of events) {
    const sig = parseSignature(ev.params);
    if (!activeFunctions.has(ev.name)) {
      activeFunctions.set(ev.name, new Map());
    }
    const sigMap = activeFunctions.get(ev.name);
    if (ev.kind === 'create') {
      sigMap.set(sig, file);
    } else {
      sigMap.delete(sig);
    }
  }
}

const violations = [];
for (const [name, sigMap] of activeFunctions.entries()) {
  if (sigMap.size <= 1) continue;
  if (LEGACY_RLS_HELPER_ALLOWLIST.has(name)) continue;
  violations.push({ name, sigs: Array.from(sigMap.entries()) });
}

if (violations.length > 0) {
  console.error(
    `[check-sql-overloads] FAILED: Found ${violations.length} colliding SQL function overload(s):`
  );
  for (const v of violations) {
    console.error(`  - ${v.name}:`);
    for (const [sig, file] of v.sigs) {
      console.error(`      ${sig}  @ ${file}`);
    }
  }
  console.error(
    'Fix: Explicitly DROP FUNCTION IF EXISTS public.<name>(<old_signature>); before/after changing parameters.'
  );
  process.exit(1);
}

console.log(
  `[check-sql-overloads] OK: 0 colliding SQL function overloads across ${files.length} migrations.`
);
