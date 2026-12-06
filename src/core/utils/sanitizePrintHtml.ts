/* eslint-disable no-control-regex */
/**
 * HTML escaping & DOMParser-based sanitization for print/PDF HTML sinks.
 * Preserves safe invoice/report layout markup, inline styles, and raster QR data URLs
 * while stripping active content (scripts, iframes, objects, forms, event handlers,
 * javascript:/vbscript:/unsafe data URIs, and CSS expressions/@import).
 */

const FORBIDDEN_TAGS = new Set([
  'script',
  'style',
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

const URL_ATTRIBUTES = new Set([
  'href',
  'src',
  'srcset',
  'xlink:href',
  'action',
  'formaction',
  'poster',
  'data',
  'background',
  'ping',
]);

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
  // Strip C0/C1 control characters and whitespace (browsers ignore leading \x00-\x20 before schemes)
  // eslint-disable-next-line no-control-regex
  const stripped = rawValue.replace(/[\u0000-\u001f\u007f-\u009f\s]+/g, '');
  const normalized = stripped.toLowerCase();
  if (normalized === '') return true;
  if (normalized.startsWith('#') || normalized.startsWith('/')) return true;
  if (normalized.startsWith('http://') || normalized.startsWith('https://')) return true;
  if (normalized.startsWith('blob:')) return true;
  if (normalized.startsWith('data:')) {
    return SAFE_DATA_IMAGE_RE.test(stripped);
  }
  if (normalized.startsWith('javascript:') || normalized.startsWith('vbscript:')) {
    return false;
  }
  return !/^[a-z0-9+.-]+:/i.test(normalized);
}

export function sanitizeInlineStyle(styleValue: string): string {
  if (styleValue === '') return '';
  // Strip CSS comments and CSS backslash hex escapes before scanning dangerous tokens
  const cleaned = styleValue
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/\\[0-9a-f]{1,6}\s?/gi, '')
    .replace(/\\/g, '');

  const safeDecls = cleaned
    .split(';')
    .map(decl => decl.trim())
    .filter(decl => {
      if (decl === '') return false;
      return !/(@import|expression\s*\(|url\s*\(|javascript\s*:|vbscript\s*:|-moz-binding|behavior\s*:)/i.test(
        decl
      );
    });

  return safeDecls.join('; ');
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
        /<\s*(script|style|iframe|object|embed|form|base|meta|link|template|noscript|foreignobject|applet)[^>]*>[\s\S]*?<\/\s*\1\s*>/gi,
        ''
      )
      .replace(
        /<\s*(script|style|iframe|object|embed|form|base|meta|link|template|noscript|foreignobject|applet)[^>]*\/?>/gi,
        ''
      )
      .replace(/\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, '')
      .replace(
        /\s+(href|src|srcset|xlink:href|action|formaction|poster|data|background|ping)\s*=\s*(?:"[\s\u0000-\u001f]*(?:javascript|vbscript|data:text\/html)[^"]*"|'[\s\u0000-\u001f]*(?:javascript|vbscript|data:text\/html)[^']*')/gi,
        ''
      );
  }

  const doc = new DOMParser().parseFromString(html, 'text/html');
  sanitizeDomTree(doc.body);
  return doc.body.innerHTML;
}
