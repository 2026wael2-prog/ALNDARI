/**
 * shareUtils.ts
 * Shared utility for WhatsApp direct file sharing & mobile native share with fallback
 */

import { resolveWhatsAppPhone } from './whatsapp';

const XLSX_MIME = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

/**
 * Returns true only on mobile browsers (Android / iOS) where navigator.share({ files })
 * routes directly to native messaging apps rather than Windows/macOS OS Share Sheets.
 */
export const isMobileShareDevice = (): boolean =>
  typeof navigator !== 'undefined' &&
  /Android|iPhone|iPad|iPod/i.test(navigator.userAgent || '');

/**
 * Normalizes Yemeni / Saudi / international phone numbers (including Arabic digits)
 * into clean international digits suitable for https://wa.me/<phone>.
 */
export const normalizeWhatsAppPhone = (phone?: string | null, fallbackText?: string | null): string =>
  resolveWhatsAppPhone(phone, fallbackText);

const buildWaLink = (text: string, phone?: string): string => {
  const cleanPhone = normalizeWhatsAppPhone(phone);
  const encoded = encodeURIComponent(text);
  if (cleanPhone.length >= 9) {
    return isMobileShareDevice()
      ? `https://wa.me/${cleanPhone}?text=${encoded}`
      : `https://web.whatsapp.com/send?phone=${cleanPhone}&text=${encoded}`;
  }
  return isMobileShareDevice()
    ? `https://wa.me/?text=${encoded}`
    : `https://web.whatsapp.com/send?text=${encoded}`;
};

const navigateToWhatsApp = (waUrl: string, preOpenedWindow?: Window | null): void => {
  if (preOpenedWindow && !preOpenedWindow.closed) {
    preOpenedWindow.location.href = waUrl;
  } else {
    window.open(waUrl, '_blank', 'noopener,noreferrer');
  }
};

const triggerDirectDownload = (blob: Blob, fileName: string): void => {
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = fileName;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => {
    URL.revokeObjectURL(url);
  }, 4000);
};

/** Checks whether the current mobile device supports native binary file sharing. */
export const canNativeShareBinaryFile = (file: File): boolean =>
  isMobileShareDevice() &&
  typeof navigator !== 'undefined' &&
  typeof navigator.canShare === 'function' &&
  navigator.canShare({ files: [file] });

/**
 * Share an Excel file using navigator.share API (mobile-first).
 * On desktop browsers, downloads the file and opens the customer's direct WhatsApp chat.
 */
export const shareExcelFile = async (
  blob: Blob,
  filename: string,
  title: string,
  text: string,
  phone?: string,
  preOpenedWindow?: Window | null
): Promise<void> => {
  const normalizedName = sanitizeExcelFileName(filename);
  const file = new File([blob], normalizedName, { type: XLSX_MIME });

  if (canNativeShareBinaryFile(file)) {
    try {
      await navigator.share({ files: [file], title, text });
      if (preOpenedWindow && !preOpenedWindow.closed) {
        preOpenedWindow.close();
      }
      return;
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') {
        if (preOpenedWindow && !preOpenedWindow.closed) {
          preOpenedWindow.close();
        }
        return;
      }
    }
  }

  triggerDirectDownload(blob, normalizedName);
  navigateToWhatsApp(buildWaLink(text, phone), preOpenedWindow);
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
  /** Optional customer phone number to route directly to their WhatsApp chat. */
  phone?: string | undefined;
  /** Optional pre-opened window to avoid popup blockers after async blob generation. */
  preOpenedWindow?: Window | null | undefined;
  /** Downloads the workbook when the native share sheet is unavailable. */
  onDownloadFallback: () => Promise<void>;
}

/**
 * Shares an Excel workbook via the native share sheet on mobile when available;
 * otherwise downloads it and opens the customer's direct WhatsApp chat.
 */
export const shareSpreadsheet = async ({
  blob,
  fileName,
  shareTitle,
  shareText,
  fallbackText,
  phone,
  preOpenedWindow,
  onDownloadFallback,
}: ShareSpreadsheetOptions): Promise<void> => {
  const normalizedName = sanitizeExcelFileName(fileName);
  const file = new File([blob], normalizedName, { type: XLSX_MIME });

  if (canNativeShareBinaryFile(file)) {
    try {
      await navigator.share({ files: [file], title: shareTitle, text: shareText });
      if (preOpenedWindow && !preOpenedWindow.closed) {
        preOpenedWindow.close();
      }
      return;
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') {
        if (preOpenedWindow && !preOpenedWindow.closed) {
          preOpenedWindow.close();
        }
        return;
      }
    }
  }

  // Fallback: open WhatsApp FIRST inside user activation (or via preOpenedWindow),
  // then trigger the workbook download.
  navigateToWhatsApp(buildWaLink(fallbackText, phone), preOpenedWindow);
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
  /** When false, desktop fallback only downloads the PDF instead of opening WhatsApp. */
  openWhatsAppOnDesktop?: boolean | undefined;
  /** Optional window pre-opened synchronously during the click event so desktop browsers never block WhatsApp after async PDF generation. */
  preOpenedWindow?: Window | null | undefined;
}

export interface ShareExcelViaWhatsAppOptions {
  blob: Blob;
  fileName: string;
  shareTitle: string;
  shareText: string;
  phone?: string | undefined;
  file?: File | undefined;
  openWhatsAppOnDesktop?: boolean | undefined;
  preOpenedWindow?: Window | null | undefined;
}

const sanitizeWithExtension = (fileName: string, ext: '.pdf' | '.xlsx', fallbackBase: string): string => {
  const cleaned = fileName
    .trim()
    .replace(/[/\\:*?"<>|]+/g, '_')
    .replace(/\s+/g, '_');
  const base = cleaned || fallbackBase;
  return base.toLowerCase().endsWith(ext) ? base : `${base}${ext}`;
};

/** Sanitizes an arbitrary filename and guarantees a `.pdf` extension. */
export const sanitizePdfFileName = (fileName: string): string =>
  sanitizeWithExtension(fileName, '.pdf', 'document');

/** Sanitizes an arbitrary filename and guarantees an `.xlsx` extension. */
export const sanitizeExcelFileName = (fileName: string): string =>
  sanitizeWithExtension(fileName, '.xlsx', 'document');

/** Builds a clean WhatsApp chat URL with NO prefilled text (direct WhatsApp Web chat on desktop, wa.me on mobile). */
export const buildCleanWhatsAppChatLink = (phone?: string): string => {
  const cleanPhone = normalizeWhatsAppPhone(phone);
  if (cleanPhone.length >= 9) {
    return isMobileShareDevice()
      ? `https://wa.me/${cleanPhone}`
      : `https://web.whatsapp.com/send?phone=${cleanPhone}`;
  }
  return isMobileShareDevice() ? 'https://wa.me/' : 'https://web.whatsapp.com/';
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

/** Wraps an Excel Blob into a strongly typed `File`. */
export const createExcelFile = (blob: Blob, fileName: string): File => {
  const normalizedName = sanitizeExcelFileName(fileName);
  return new File([blob], normalizedName, { type: XLSX_MIME });
};

/** Checks whether the current mobile device supports native binary file sharing for a PDF. */
export const canNativeSharePdfFile = (file: File): boolean => canNativeShareBinaryFile(file);

/** Triggers a direct browser download for a PDF Blob and returns the sanitized filename. */
export const downloadPdfBlob = (blob: Blob, fileName: string): string => {
  const normalizedName = sanitizePdfFileName(fileName);
  triggerDirectDownload(blob, normalizedName);
  return normalizedName;
};

/** Triggers a direct browser download for an Excel Blob and returns the sanitized filename. */
export const downloadExcelBlob = (blob: Blob, fileName: string): string => {
  const normalizedName = sanitizeExcelFileName(fileName);
  triggerDirectDownload(blob, normalizedName);
  return normalizedName;
};

/** Converts a Blob into a raw Base64 payload (without the `data:...;base64,` prefix). */
export const blobToBase64 = (blob: Blob): Promise<string> =>
  new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onloadend = () => {
      const result = typeof reader.result === 'string' ? reader.result : '';
      const commaIdx = result.indexOf(',');
      resolve(commaIdx >= 0 ? result.slice(commaIdx + 1) : result);
    };
    reader.onerror = () => reject(new Error('Failed to read blob'));
    reader.readAsDataURL(blob);
  });

type ShareViaWhatsAppResult = 'native' | 'aborted' | 'downloaded' | 'download_and_wa';

const shareBinaryViaWhatsApp = async ({
  blob,
  normalizedName,
  file,
  shareText,
  phone,
  openWhatsAppOnDesktop,
  preOpenedWindow,
}: {
  blob: Blob;
  normalizedName: string;
  file: File;
  shareText?: string | undefined;
  phone?: string | undefined;
  openWhatsAppOnDesktop: boolean;
  preOpenedWindow?: Window | null | undefined;
}): Promise<ShareViaWhatsAppResult> => {
  if (canNativeShareBinaryFile(file)) {
    try {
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

  triggerDirectDownload(blob, normalizedName);

  if (!openWhatsAppOnDesktop) {
    if (preOpenedWindow && !preOpenedWindow.closed) {
      preOpenedWindow.close();
    }
    return 'downloaded';
  }

  const caption = shareText?.trim() || `مرفق ملف ${normalizedName}`;
  navigateToWhatsApp(buildWaLink(caption, phone), preOpenedWindow);
  return 'download_and_wa';
};

/**
 * Shares a generated PDF file via the native mobile share sheet (`files` ONLY),
 * or downloads the PDF and opens the customer's direct WhatsApp chat on desktop.
 */
export const sharePdfViaWhatsApp = async ({
  blob,
  fileName,
  shareText,
  phone,
  file: providedFile,
  openWhatsAppOnDesktop = true,
  preOpenedWindow,
}: SharePdfOptions): Promise<ShareViaWhatsAppResult> => {
  const normalizedName = sanitizePdfFileName(fileName);
  const file = providedFile ?? createPdfFile(blob, normalizedName);
  return shareBinaryViaWhatsApp({
    blob,
    normalizedName,
    file,
    shareText,
    phone,
    openWhatsAppOnDesktop,
    preOpenedWindow,
  });
};

/**
 * Shares a generated Excel (.xlsx) file via the native mobile share sheet,
 * or downloads the workbook and opens the customer's direct WhatsApp chat on desktop.
 */
export const shareExcelViaWhatsApp = async ({
  blob,
  fileName,
  shareText,
  phone,
  file: providedFile,
  openWhatsAppOnDesktop = true,
  preOpenedWindow,
}: ShareExcelViaWhatsAppOptions): Promise<ShareViaWhatsAppResult> => {
  const normalizedName = sanitizeExcelFileName(fileName);
  const file = providedFile ?? createExcelFile(blob, normalizedName);
  return shareBinaryViaWhatsApp({
    blob,
    normalizedName,
    file,
    shareText,
    phone,
    openWhatsAppOnDesktop,
    preOpenedWindow,
  });
};

/** Opens WhatsApp with a prefilled formatted text message. */
export const shareTextViaWhatsApp = (text: string, phone?: string): void => {
  window.open(buildWaLink(text, phone), '_blank', 'noopener,noreferrer');
};
