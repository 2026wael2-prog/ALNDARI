import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  shareSpreadsheet,
  shareExcelFile,
  sharePdfViaWhatsApp,
  sanitizePdfFileName,
} from './shareUtils';

describe('shareSpreadsheet', () => {
  const blob = new Blob(['dummy'], {
    type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  });
  const options = {
    blob,
    fileName: 'فاتورة_100.xlsx',
    shareTitle: 'فاتورة 100',
    shareText: 'مرفق فاتورة رقم 100',
    fallbackText: 'مرفق فاتورة رقم 100. يرجى الاطلاع على الملف المرفق.',
    onDownloadFallback: vi.fn().mockResolvedValue(undefined),
  };

  beforeEach(() => {
    vi.restoreAllMocks();
  });

  afterEach(() => {
    delete (navigator as unknown as { canShare?: unknown }).canShare;
    vi.restoreAllMocks();
  });

  it('uses the native share sheet when canShare supports files', async () => {
    const canShare = vi.fn().mockReturnValue(true);
    const share = vi.fn().mockResolvedValue(undefined);
    (navigator as unknown as { canShare: unknown }).canShare = canShare;
    (navigator as unknown as { share: unknown }).share = share;

    await shareSpreadsheet(options);

    expect(canShare).toHaveBeenCalledTimes(1);
    expect(share).toHaveBeenCalledTimes(1);
    expect(options.onDownloadFallback).not.toHaveBeenCalled();
    // Ensure the file MIME is preserved
    const callArgs = share.mock.calls[0][0] as { files: File[] };
    expect(callArgs.files[0].name).toBe('فاتورة_100.xlsx');
    expect(callArgs.files[0].type).toBe(
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    );
  });

  it('falls back to download + WhatsApp when canShare is unavailable', async () => {
    // No canShare — simulate an unsupported browser (e.g. desktop Chrome).
    (navigator as unknown as { canShare?: unknown }).canShare = undefined;

    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);

    await shareSpreadsheet(options);

    expect(options.onDownloadFallback).toHaveBeenCalledTimes(1);
    expect(openSpy).toHaveBeenCalledTimes(1);
    const url = openSpy.mock.calls[0][0] as string;
    expect(url.startsWith('https://wa.me/?text=')).toBe(true);
  });

  it('falls back to download + WhatsApp when canShare rejects files', async () => {
    const canShare = vi.fn().mockReturnValue(false);
    (navigator as unknown as { canShare: unknown }).canShare = canShare;

    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);

    await shareSpreadsheet(options);

    expect(options.onDownloadFallback).toHaveBeenCalledTimes(1);
    expect(openSpy).toHaveBeenCalledTimes(1);
  });

  it('falls back to download + WhatsApp when the native share sheet fails', async () => {
    // سطح المكتب قد يفشل فيه share() (NotAllowedError لأنها تُنادى بعد await) —
    // يجب أن ينزل إلى المسار المضمون بدل أن ينتهي الزر بلا أثر.
    const canShare = vi.fn().mockReturnValue(true);
    const share = vi.fn().mockRejectedValue(new Error('share failed'));
    (navigator as unknown as { canShare: unknown }).canShare = canShare;
    (navigator as unknown as { share: unknown }).share = share;

    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);

    await expect(shareSpreadsheet(options)).resolves.toBeUndefined();

    expect(options.onDownloadFallback).toHaveBeenCalledTimes(1);
    expect(openSpy).toHaveBeenCalledTimes(1);
    expect((openSpy.mock.calls[0][0] as string).startsWith('https://wa.me/?text=')).toBe(true);
  });

  it('does not force the fallback when the user cancels the share sheet', async () => {
    const canShare = vi.fn().mockReturnValue(true);
    const share = vi.fn().mockRejectedValue(new DOMException('cancelled', 'AbortError'));
    (navigator as unknown as { canShare: unknown }).canShare = canShare;
    (navigator as unknown as { share: unknown }).share = share;

    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);

    await expect(shareSpreadsheet(options)).resolves.toBeUndefined();

    expect(options.onDownloadFallback).not.toHaveBeenCalled();
    expect(openSpy).not.toHaveBeenCalled();
  });
});

describe('shareExcelFile (legacy)', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    delete (navigator as unknown as { canShare?: unknown }).canShare;
  });

  it('shares natively when available', async () => {
    const canShare = vi.fn().mockReturnValue(true);
    const share = vi.fn().mockResolvedValue(undefined);
    (navigator as unknown as { canShare: unknown }).canShare = canShare;
    (navigator as unknown as { share: unknown }).share = share;

    await shareExcelFile(new Blob(['x']), 'test.xlsx', 'T', 'text');

    expect(share).toHaveBeenCalledTimes(1);
  });
});

describe('sharePdfViaWhatsApp', () => {
  const pdfBlob = new Blob(['%PDF-1.4'], { type: 'application/pdf' });
  const originalCreateObjectURL = URL.createObjectURL;
  const originalRevokeObjectURL = URL.revokeObjectURL;
  let createObjectUrlMock: ReturnType<typeof vi.fn>;
  let revokeObjectUrlMock: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    vi.restoreAllMocks();
    createObjectUrlMock = vi.fn().mockReturnValue('blob:mock-pdf');
    revokeObjectUrlMock = vi.fn();
    URL.createObjectURL = createObjectUrlMock as unknown as typeof URL.createObjectURL;
    URL.revokeObjectURL = revokeObjectUrlMock as unknown as typeof URL.revokeObjectURL;
  });

  afterEach(() => {
    delete (navigator as unknown as { canShare?: unknown }).canShare;
    delete (navigator as unknown as { share?: unknown }).share;
    URL.createObjectURL = originalCreateObjectURL;
    URL.revokeObjectURL = originalRevokeObjectURL;
    vi.restoreAllMocks();
  });

  it('sanitizes unsafe filename characters and ensures .pdf extension', () => {
    expect(sanitizePdfFileName('فاتورة/2026:1*؟')).toBe('فاتورة_2026_1_؟.pdf');
    expect(sanitizePdfFileName('bond.PDF')).toBe('bond.PDF');
  });

  it('shares ONLY { files: [file] } without mixing text when navigator.canShare supports PDF', async () => {
    const canShare = vi.fn().mockReturnValue(true);
    const share = vi.fn().mockResolvedValue(undefined);
    (navigator as unknown as { canShare: unknown }).canShare = canShare;
    (navigator as unknown as { share: unknown }).share = share;

    const result = await sharePdfViaWhatsApp({
      blob: pdfBlob,
      fileName: 'فاتورة_101',
      shareTitle: 'فاتورة #101',
      shareText: 'مرفق فاتورة رقم 101 بصيغة PDF',
      phone: '0501234567',
    });

    expect(result).toBe('native');
    expect(share).toHaveBeenCalledTimes(1);
    const payload = share.mock.calls[0][0] as { files: File[]; text?: string; title?: string };
    expect(payload.files).toHaveLength(1);
    expect(payload.files[0].name).toBe('فاتورة_101.pdf');
    expect(payload.files[0].type).toBe('application/pdf');
    expect(payload.text).toBeUndefined();
    expect(payload.title).toBeUndefined();
  });

  it('returns aborted cleanly without downloading or opening WhatsApp on AbortError', async () => {
    const canShare = vi.fn().mockReturnValue(true);
    const share = vi.fn().mockRejectedValue(new DOMException('cancelled', 'AbortError'));
    (navigator as unknown as { canShare: unknown }).canShare = canShare;
    (navigator as unknown as { share: unknown }).share = share;
    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);

    const result = await sharePdfViaWhatsApp({
      blob: pdfBlob,
      fileName: 'سند_55',
      shareTitle: 'سند #55',
      shareText: 'مرفق سند بصيغة PDF',
    });

    expect(result).toBe('aborted');
    expect(openSpy).not.toHaveBeenCalled();
    expect(createObjectUrlMock).not.toHaveBeenCalled();
  });

  it('downloads PDF without opening WhatsApp when openWhatsAppOnDesktop is false', async () => {
    (navigator as unknown as { canShare?: unknown }).canShare = undefined;
    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);
    const clickSpy = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});

    const result = await sharePdfViaWhatsApp({
      blob: pdfBlob,
      fileName: 'فاتورة_200',
      shareTitle: 'فاتورة #200',
      shareText: 'مرفق فاتورة رقم 200 بصيغة PDF',
      phone: '0771234567',
      openWhatsAppOnDesktop: false,
    });

    expect(result).toBe('downloaded');
    expect(clickSpy).toHaveBeenCalledTimes(1);
    expect(openSpy).not.toHaveBeenCalled();
  });

  it('downloads PDF and opens clean wa.me/<phone> without ?text= when desktop fallback runs', async () => {
    (navigator as unknown as { canShare?: unknown }).canShare = undefined;
    const openSpy = vi.spyOn(window, 'open').mockImplementation(() => null);
    const clickSpy = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});

    const result = await sharePdfViaWhatsApp({
      blob: pdfBlob,
      fileName: 'سند_99',
      shareTitle: 'سند #99',
      shareText: 'مرفق سند رقم 99 بصيغة PDF',
      phone: '0771234567',
    });

    expect(result).toBe('download_and_wa');
    expect(clickSpy).toHaveBeenCalledTimes(1);
    expect(openSpy).toHaveBeenCalledWith(
      'https://wa.me/967771234567',
      '_blank',
      'noopener,noreferrer'
    );
  });
});
