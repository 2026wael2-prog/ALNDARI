/**
 * shareUtils.ts
 * Shared utility for native file sharing via navigator.share with fallback
 */

/**
 * Share an Excel file using navigator.share API (mobile-first).
 * Falls back to direct download + WhatsApp link on unsupported browsers.
 *
 * @param blob - The Excel file Blob
 * @param filename - File name (e.g., "فاتورة_1001.xlsx")
 * @param title - Share title
 * @param text - Share body text
 */
export const shareExcelFile = async (
  blob: Blob,
  filename: string,
  title: string,
  text: string
): Promise<void> => {
  const file = new File([blob], filename, {
    type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  });

  if (typeof navigator.canShare === 'function' && navigator.canShare({ files: [file] })) {
    await navigator.share({ files: [file], title, text });
  } else {
    // Fallback: trigger download + open WhatsApp web
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = filename;
    a.click();
    URL.revokeObjectURL(url);

    const encodedText = encodeURIComponent(text);
    window.open(`https://wa.me/?text=${encodedText}`, '_blank', 'noopener,noreferrer');
  }
};

export interface ShareSpreadsheetOptions {
  /** The generated workbook blob (e.g. from `generateInvoiceExcelBlob`). */
  blob: Blob;
  /** Download/share filename, e.g. `فاتورة_100.xlsx`. */
  fileName: string;
  /** `navigator.share` title (native share sheet only). */
  shareTitle: string;
  /** `navigator.share` text (native share sheet only). */
  shareText: string;
  /** WhatsApp prefilled message used in the non-native fallback path. */
  fallbackText: string;
  /** Downloads the workbook when the native share sheet is unavailable. */
  onDownloadFallback: () => Promise<void>;
}

const XLSX_MIME = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

/**
 * Shares an Excel workbook via the native share sheet when available;
 * otherwise downloads it and falls back to WhatsApp deep-link sharing.
 *
 * Unlike `shareExcelFile`, the fallback path can reuse the document's real
 * exporter (e.g. `exportInvoiceToExcel`) and carry a dedicated WhatsApp
 * message distinct from the native share sheet text.
 */
export const shareSpreadsheet = async ({
  blob,
  fileName,
  shareTitle,
  shareText,
  fallbackText,
  onDownloadFallback,
}: ShareSpreadsheetOptions): Promise<void> => {
  const file = new File([blob], fileName, { type: XLSX_MIME });

  if (typeof navigator.canShare === 'function' && navigator.canShare({ files: [file] })) {
    try {
      await navigator.share({ files: [file], title: shareTitle, text: shareText });
      return;
    } catch (error) {
      // إلغاء المستخدم للمشاركة ليس فشلاً — لا نفرض مساراً بديلاً عليه.
      if (error instanceof DOMException && error.name === 'AbortError') return;
      // أي فشل آخر (NotAllowedError شائع لأن share() تُنادى بعد await، فيفقد
      // المتصفح تفعيل إيماءة النقر) يجب أن ينزل إلى المسار المضمون بدل أن ينتهي
      // الزر بلا أي أثر على الشاشة.
    }
  }

  // Fallback: open WhatsApp FIRST (still inside the click's user-gesture task),
  // then download the workbook. Calling window.open() after `await` lands outside
  // the transient user activation, so desktop browsers silently block the tab and
  // the user gets the file with no WhatsApp window — verified in Chromium.
  const text = encodeURIComponent(fallbackText);
  window.open(`https://wa.me/?text=${text}`, '_blank', 'noopener,noreferrer');
  await onDownloadFallback();
};

export interface SharePdfOptions {
  blob: Blob;
  fileName: string;
  shareTitle: string;
  shareText: string;
  phone?: string | undefined;
  /** Pre-built PDF File so navigator.share can be invoked synchronously during user click activation. */
  file?: File | undefined;
  /** When false, desktop fallback only downloads the PDF instead of opening a WhatsApp text tab. */
  openWhatsAppOnDesktop?: boolean | undefined;
  /** Optional window pre-opened synchronously during the click event so desktop browsers never block WhatsApp after async PDF generation. */
  preOpenedWindow?: Window | null | undefined;
}

const LOCAL_COUNTRY_RULES: Array<{ len: number; prefix: RegExp; country: string; stripZero: boolean }> = [
  { len: 10, prefix: /^07/, country: '967', stripZero: true },
  { len: 9, prefix: /^7[01378]/, country: '967', stripZero: false },
  { len: 10, prefix: /^05/, country: '966', stripZero: true },
  { len: 9, prefix: /^5/, country: '966', stripZero: false },
];

/**
 * Normalizes Yemeni / Saudi / international phone numbers (including Arabic digits)
 * into clean international digits suitable for https://wa.me/<phone>.
 */
export const normalizeWhatsAppPhone = (phone?: string | null): string => {
  if (phone == null || phone === '') return '';
  const western = phone.replace(/[٠-٩]/g, d => String(d.charCodeAt(0) - 0x0660));
  const raw = western.replace(/[^\d]/g, '');
  const digits = raw.startsWith('00') ? raw.slice(2) : raw;
  const matched = LOCAL_COUNTRY_RULES.find(r => digits.length === r.len && r.prefix.test(digits));
  if (matched) {
    return `${matched.country}${matched.stripZero ? digits.slice(1) : digits}`;
  }
  return digits;
};

const buildWaLink = (text: string, phone?: string): string => {
  const cleanPhone = normalizeWhatsAppPhone(phone);
  const encoded = encodeURIComponent(text);
  return cleanPhone.length >= 9
    ? `https://wa.me/${cleanPhone}?text=${encoded}`
    : `https://wa.me/?text=${encoded}`;
};

/** Sanitizes an arbitrary filename and guarantees a `.pdf` extension. */
export const sanitizePdfFileName = (fileName: string): string => {
  const cleaned = fileName
    .trim()
    .replace(/[/\\:*?"<>|]+/g, '_')
    .replace(/\s+/g, '_');
  const base = cleaned || 'document';
  return base.toLowerCase().endsWith('.pdf') ? base : `${base}.pdf`;
};

/** Builds a clean WhatsApp chat URL with NO prefilled text (so a PDF attachment isn't substituted by text). */
export const buildCleanWhatsAppChatLink = (phone?: string): string => {
  const cleanPhone = normalizeWhatsAppPhone(phone);
  return cleanPhone.length >= 9 ? `https://wa.me/${cleanPhone}` : 'https://wa.me/';
};

/** Opens a clean WhatsApp chat window without prefilled text. */
export const openWhatsAppCleanChat = (phone?: string): void => {
  window.open(buildCleanWhatsAppChatLink(phone), '_blank', 'noopener,noreferrer');
};

/** Wraps a PDF Blob into a strongly typed `File` suitable for `navigator.share({ files })`. */
export const createPdfFile = (blob: Blob, fileName: string): File => {
  const normalizedName = sanitizePdfFileName(fileName);
  return new File([blob], normalizedName, { type: 'application/pdf' });
};

/** Checks whether the current browser supports native binary file sharing for a PDF. */
export const canNativeSharePdfFile = (file: File): boolean =>
  typeof navigator !== 'undefined' &&
  typeof navigator.canShare === 'function' &&
  navigator.canShare({ files: [file] });

/** Triggers a direct browser download for a PDF Blob and returns the sanitized filename. */
export const downloadPdfBlob = (blob: Blob, fileName: string): string => {
  const normalizedName = sanitizePdfFileName(fileName);
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = normalizedName;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => {
    URL.revokeObjectURL(url);
  }, 4000);
  return normalizedName;
};

/**
 * Shares a generated PDF file via the native share sheet (`files` ONLY so WhatsApp never
 * drops the PDF in favor of plain text), or downloads the PDF cleanly on desktop.
 */
export const sharePdfViaWhatsApp = async ({
  blob,
  fileName,
  phone,
  file: providedFile,
  openWhatsAppOnDesktop = true,
  preOpenedWindow,
}: SharePdfOptions): Promise<'native' | 'aborted' | 'downloaded' | 'download_and_wa'> => {
  const normalizedName = sanitizePdfFileName(fileName);
  const file = providedFile ?? createPdfFile(blob, normalizedName);

  if (canNativeSharePdfFile(file)) {
    try {
      // Pass ONLY `{ files: [file] }` — mixing `text` causes Android/iOS WhatsApp
      // to treat the intent as text or throw TypeError when `canShare` only checked `files`.
      await navigator.share({ files: [file] });
      if (preOpenedWindow && !preOpenedWindow.closed) {
        preOpenedWindow.close();
      }
      return 'native';
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') {
        if (preOpenedWindow && !preOpenedWindow.closed) {
          preOpenedWindow.close();
        }
        return 'aborted';
      }
    }
  }

  // Fallback when native binary sharing isn't available: download the PDF
  downloadPdfBlob(blob, normalizedName);

  if (!openWhatsAppOnDesktop) {
    if (preOpenedWindow && !preOpenedWindow.closed) {
      preOpenedWindow.close();
    }
    return 'downloaded';
  }

  const waUrl = buildCleanWhatsAppChatLink(phone);
  if (preOpenedWindow && !preOpenedWindow.closed) {
    preOpenedWindow.location.href = waUrl;
  } else {
    window.open(waUrl, '_blank', 'noopener,noreferrer');
  }
  return 'download_and_wa';
};

/** Opens WhatsApp with a prefilled formatted text message. */
export const shareTextViaWhatsApp = (text: string, phone?: string): void => {
  window.open(buildWaLink(text, phone), '_blank', 'noopener,noreferrer');
};
