// ============================================================
// Shared Outbound SSRF Guard for Supabase Edge Functions
// ============================================================

export class SsrfBlockedError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'SsrfBlockedError';
  }
}

function isBlockedIpv4(host: string): boolean {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (!m) return false;
  const a = Number(m[1]);
  const b = Number(m[2]);
  if (a === 10 || a === 127 || a === 0) return true;
  if (a === 169 && b === 254) return true; // link-local / cloud metadata
  if (a === 172 && b >= 16 && b <= 31) return true; // RFC1918
  if (a === 192 && b === 168) return true; // RFC1918
  if (a === 100 && b >= 64 && b <= 127) return true; // CGNAT
  return true; // Reject ALL raw IPv4 literals by policy
}

function isBlockedHostname(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/\.$/, '');
  if (!host) return true;

  if (
    host === 'localhost' ||
    host.endsWith('.localhost') ||
    host.endsWith('.local') ||
    host.endsWith('.internal') ||
    host === 'metadata.google.internal' ||
    host === 'metadata'
  ) {
    return true;
  }

  // Reject all IPv6 literals ([::1], [fc00::], [fe80::], etc.)
  if (host.startsWith('[') || host.includes(':')) {
    return true;
  }

  // Reject all raw IPv4 literals including private/loopback/metadata
  if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(host)) {
    return isBlockedIpv4(host);
  }

  return false;
}

export interface OutboundUrlOptions {
  allowedHosts?: readonly string[];
}

/**
 * Validates that an outbound URL uses strict HTTPS, carries no embedded credentials,
 * does not target private/loopback/metadata addresses, and (if provided) matches
 * an explicit host allowlist.
 */
export function assertSafeOutboundUrl(
  rawUrl: string,
  opts?: OutboundUrlOptions
): URL {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    throw new SsrfBlockedError('Invalid outbound URL');
  }

  if (parsed.protocol !== 'https:') {
    throw new SsrfBlockedError('Outbound URL must use HTTPS');
  }

  if (parsed.username || parsed.password) {
    throw new SsrfBlockedError('Outbound URL must not contain credentials');
  }

  if (isBlockedHostname(parsed.hostname)) {
    throw new SsrfBlockedError('Outbound URL targets a blocked or internal host');
  }

  if (opts?.allowedHosts && opts.allowedHosts.length > 0) {
    const host = parsed.hostname.toLowerCase();
    const ok = opts.allowedHosts.some((domain) => {
      const d = domain.toLowerCase();
      return host === d || host.endsWith(`.${d}`);
    });
    if (!ok) {
      throw new SsrfBlockedError('Outbound URL host is not in the allowlist');
    }
  }

  return parsed;
}

/**
 * Performs a fetch after SSRF validation with redirects disabled (`redirect: 'error'`).
 */
export async function safeOutboundFetch(
  rawUrl: string,
  init?: RequestInit,
  opts?: OutboundUrlOptions
): Promise<Response> {
  const safeUrl = assertSafeOutboundUrl(rawUrl, opts);
  return await fetch(safeUrl.toString(), {
    ...init,
    redirect: 'error',
  });
}
