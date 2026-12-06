import { describe, expect, it } from 'vitest';
import { escapeHtmlText, sanitizePrintHtml } from './sanitizePrintHtml';

describe('sanitizePrintHtml', () => {
  it('escapes HTML special characters safely', () => {
    expect(escapeHtmlText('<script>"alert" & \'xss\'</script>')).toBe(
      '&lt;script&gt;&quot;alert&quot; &amp; &#39;xss&#39;&lt;/script&gt;'
    );
  });

  it('strips active XSS payloads (script, iframe, onerror, javascript href, CSS expressions)', () => {
    const dirty = `
      <div class="invoice-box" style="color:#0f172a;background:expression(alert(1));">
        <script>window.__pwned = true;</script>
        <iframe src="https://evil.example"></iframe>
        <img src="x" onerror="alert(1)" />
        <a href="javascript:alert(2)">رابط</a>
        <div onclick="steal()" style="font-weight:700;@import url('https://evil.example/a.css');">تفاصيل الفاتورة</div>
      </div>
    `;

    const clean = sanitizePrintHtml(dirty);
    expect(clean).not.toMatch(/<script/i);
    expect(clean).not.toMatch(/<iframe/i);
    expect(clean).not.toMatch(/onerror\s*=/i);
    expect(clean).not.toMatch(/onclick\s*=/i);
    expect(clean).not.toMatch(/javascript:/i);
    expect(clean).not.toMatch(/expression\s*\(/i);
    expect(clean).not.toMatch(/@import/i);
    expect(clean).toContain('invoice-box');
    expect(clean).toContain('تفاصيل الفاتورة');
  });

  it('preserves valid RTL invoice table HTML, safe inline styles, and base64 PNG QR images', () => {
    const validInvoiceHtml = `
      <div dir="rtl" style="width:794px;background:#ffffff;">
        <img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ" alt="QR" />
        <img src="data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==" alt="Bad" />
        <table><tbody><tr><td style="padding:6px;">فلتر زيت أصلي</td></tr></tbody></table>
      </div>
    `;

    const clean = sanitizePrintHtml(validInvoiceHtml);
    expect(clean).toContain('dir="rtl"');
    expect(clean).toContain('data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ');
    expect(clean).not.toContain('data:text/html');
    expect(clean).toContain('فلتر زيت أصلي');
  });

  it('neutralizes control-char javascript URLs, <style> tags, CSS url(), and CSS hex escapes', () => {
    const bypassAttempt = `
      <div>
        <style>@import url('https://evil.example/exfil.css');</style>
        <a href="\u0001javascript:alert(1)">خبيث</a>
        <div style="background-image:url(https://evil.example/pixel.png);width:\\65xpression(alert(1));color:#111;">آمن</div>
      </div>
    `;
    const clean = sanitizePrintHtml(bypassAttempt);
    expect(clean).not.toMatch(/<style/i);
    expect(clean).not.toMatch(/javascript:/i);
    expect(clean).not.toMatch(/url\s*\(/i);
    expect(clean).not.toMatch(/65xpression/i);
    expect(clean).toContain('آمن');
  });
});
