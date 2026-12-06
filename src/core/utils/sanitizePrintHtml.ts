/**
 * HTML escaping & DOMParser-based sanitization for print/PDF HTML sinks.
 * Preserves safe invoice/report layout markup, inline styles, and raster QR data URLs
 * while stripping active content (scripts, iframes, objects, forms, event handlers,
 * javascript:/vbscript:/unsafe data URIs, and CSS expressions/@import).
 */

const FORBIDDEN_TAGS = new Set([
  'script',
  'iframe',
  'object',
  'embed',
  'form',
  'base',
  'meta',
  'link',
  'template',
  'noscript',
  'foreignobject',
  'applet',
]);

const URL_ATTRIBUTES = new Set(['href', 'src', 'xlink:href', 'action', 'formaction']);

const SAFE_DATA_IMAGE_RE = /^data:image\/(png|jpeg|jpg|webp|gif);base64,[a-z0-9+/=]+$/i;

export function escapeHtmlText(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

export function isSafeAttributeUrl(rawValue: string): boolean {
  const normalized = rawValue.replace(/\s+/g, '').trim().toLowerCase();
  if (normalized === '') return true;
  if (normalized.startsWith('#') || normalized.startsWith('/')) return true;
  if (normalized.startsWith('http://') || normalized.startsWith('https://')) return true;
  if (normalized.startsWith('blob:')) return true;
  if (normalized.startsWith('data:')) {
    return SAFE_DATA_IMAGE_RE.test(rawValue.trim());
  }
  if (normalized.startsWith('javascript:') || normalized.startsWith('vbscript:')) {
    return false;
  }
  return !/^[a-z0-9+.-]+:/i.test(normalized);
}

export function sanitizeInlineStyle(styleValue: string): string {
  if (styleValue === '') return '';
  let cleaned = styleValue.replace(/\/\*[\s\S]*?\*\//g, '');
  if (/(@import|expression\s*\(|javascript\s*:|vbscript\s*:|-moz-binding)/i.test(cleaned)) {
    cleaned = cleaned
      .replace(/@import[^;]*;?/gi, '')
      .replace(/expression\s*\([^)]*\)/gi, '')
      .replace(/javascript\s*:[^;]*/gi, '')
      .replace(/vbscript\s*:[^;]*/gi, '')
      .replace(/-moz-binding\s*:[^;]*/gi, '');
  }
  return cleaned.trim();
}

function sanitizeElementAttributes(el: Element): void {
  for (const attr of Array.from(el.attributes)) {
    const name = attr.name.toLowerCase();
    if (name.startsWith('on') || name === 'srcdoc') {
      el.removeAttribute(attr.name);
      continue;
    }
    if (URL_ATTRIBUTES.has(name) && !isSafeAttributeUrl(attr.value)) {
      el.removeAttribute(attr.name);
      continue;
    }
    if (name === 'style') {
      const safeStyle = sanitizeInlineStyle(attr.value);
      if (safeStyle !== '') {
        el.setAttribute('style', safeStyle);
      } else {
        el.removeAttribute('style');
      }
    }
  }
}

function sanitizeDomTree(root: Element): void {
  for (const child of Array.from(root.children)) {
    if (FORBIDDEN_TAGS.has(child.tagName.toLowerCase())) {
      child.remove();
      continue;
    }
    sanitizeElementAttributes(child);
    sanitizeDomTree(child);
  }
}

export function sanitizePrintHtml(html: string): string {
  if (html === '') return '';

  if (typeof DOMParser === 'undefined') {
    return html
      .replace(
        /<\s*(script|iframe|object|embed|form|base|meta|link|template|noscript|foreignobject)[^>]*>[\s\S]*?<\/\s*\1\s*>/gi,
        ''
      )
      .replace(
        /<\s*(script|iframe|object|embed|form|base|meta|link|template|noscript|foreignobject)[^>]*\/?>/gi,
        ''
      )
      .replace(/\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, '')
      .replace(
        /\s+(href|src|xlink:href|action|formaction)\s*=\s*(?:"\s*(?:javascript|vbscript|data:text\/html)[^"]*"|'\s*(?:javascript|vbscript|data:text\/html)[^']*')/gi,
        ''
      );
  }

  const doc = new DOMParser().parseFromString(html, 'text/html');
  sanitizeDomTree(doc.body);
  return doc.body.innerHTML;
}
