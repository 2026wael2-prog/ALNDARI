/**
 * WhatsApp deep-link helpers (pure functions, zero dependencies).
 *
 * Canonical home for these helpers: they used to live inside
 * `features/debts/lib/whatsapp.ts` and were imported across feature
 * boundaries by sales/parties code (audit F22). That file now re-exports
 * from here so a single implementation is shared by every feature.
 */

const LOCAL_COUNTRY_RULES: Array<{
  len: number;
  prefix: RegExp;
  country: string;
  stripZero: boolean;
}> = [
  { len: 10, prefix: /^07/, country: '967', stripZero: true },
  { len: 9, prefix: /^7[01378]/, country: '967', stripZero: false },
  { len: 10, prefix: /^05/, country: '966', stripZero: true },
  { len: 9, prefix: /^5/, country: '966', stripZero: false },
];

const toWesternDigits = (input: string): string =>
  input
    .replace(/[٠-٩]/g, d => String(d.charCodeAt(0) - 0x0660))
    .replace(/[۰-۹]/g, d => String(d.charCodeAt(0) - 0x06f0));

const normalizeSingleCandidate = (candidate: string): string => {
  const western = toWesternDigits(candidate);
  const raw = western.replace(/[^\d]/g, '');
  let digits = raw.startsWith('00') ? raw.slice(2) : raw;

  if (digits.startsWith('96707') && digits.length === 13) {
    digits = `967${digits.slice(4)}`;
  } else if (digits.startsWith('96605') && digits.length === 13) {
    digits = `966${digits.slice(4)}`;
  }

  const matched = LOCAL_COUNTRY_RULES.find(r => digits.length === r.len && r.prefix.test(digits));
  if (matched) {
    return `${matched.country}${matched.stripZero ? digits.slice(1) : digits}`;
  }
  return digits;
};

/**
 * Extract the first plausible phone candidate from strings that contain multiple
 * phones ("771717585 / 771312202") or mixed names + numbers ("ابو بكر عقيل 773440333").
 */
export const extractFirstPhoneCandidate = (raw: string): string => {
  const western = toWesternDigits(raw).trim();
  if (western === '') return '';

  const segments = western.split(/[/|,،;\n]+|\s+-\s+/);
  for (const seg of segments) {
    const mobileMatch = seg.match(/(?:\+|00)?(?:967|966)?0?[57]\d{8}/);
    if (mobileMatch) {
      return mobileMatch[0];
    }
    const segDigits = seg.replace(/[^\d]/g, '');
    if (segDigits.length >= 9 && segDigits.length <= 15) {
      return segDigits;
    }
  }

  const fallbackMatch = western.match(/(?:\+|00)?(?:967|966)?0?[57]\d{8}/);
  if (fallbackMatch) return fallbackMatch[0];

  const anyLongDigits = western.match(/\d{9,15}/);
  if (anyLongDigits) return anyLongDigits[0];

  return western;
};

/** Strip non-digits, normalize Yemeni/Saudi prefixes (e.g. 77xxxxxxx -> 96777xxxxxxx). */
export const normalizePhoneForWhatsApp = (phone: string): string => {
  if (!phone) return '';
  const candidate = extractFirstPhoneCandidate(phone);
  return normalizeSingleCandidate(candidate);
};

/**
 * Resolves a valid WhatsApp phone number from the primary phone field,
 * or falls back to extracting a mobile number embedded inside fallbackText (e.g. party name).
 */
export const resolveWhatsAppPhone = (
  phone?: string | null,
  fallbackText?: string | null
): string => {
  if (phone != null && phone.trim() !== '') {
    const primary = normalizePhoneForWhatsApp(phone);
    if (primary.length >= 9) return primary;
  }
  if (fallbackText != null && fallbackText.trim() !== '') {
    const fallback = normalizePhoneForWhatsApp(fallbackText);
    if (fallback.length >= 9) return fallback;
  }
  return '';
};

/** Build a wa.me deep link with a pre-filled, URL-encoded message. */
export const buildWhatsAppLink = (phone: string, message: string): string => {
  const normalized = normalizePhoneForWhatsApp(phone);
  const encoded = encodeURIComponent(message);
  return normalized.length >= 9
    ? `https://wa.me/${normalized}?text=${encoded}`
    : `https://wa.me/?text=${encoded}`;
};

/** Build a web.whatsapp.com link for desktop browser use. */
export const buildWhatsAppWebLink = (phone: string, message: string): string => {
  const normalized = normalizePhoneForWhatsApp(phone);
  const encoded = encodeURIComponent(message);
  return normalized.length >= 9
    ? `https://web.whatsapp.com/send?phone=${normalized}&text=${encoded}`
    : `https://wa.me/?text=${encoded}`;
};

/** A phone is usable for WhatsApp when it has at least 9 digits. */
export const hasValidWhatsAppPhone = (phone: string | null | undefined): boolean => {
  if (phone === null || phone === undefined) return false;
  return normalizePhoneForWhatsApp(phone).length >= 9;
};