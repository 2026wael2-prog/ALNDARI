import { loadXLSX } from '../../../core/utils/excelExporterBase';
import type { PreparedDocumentAsset } from '../types';

const MAX_IMAGE_DIMENSION = 1600;
const JPEG_QUALITY = 0.85;
const MAX_SPREADSHEET_ROWS = 250;
const TESSERACT_FAST_LANG_PATH = 'https://tessdata.projectnaptha.com/4.0.0_fast';
const OCR_TIMEOUT_MS = 35_000;

const readFileAsDataUrl = (file: File): Promise<string> =>
  new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      if (typeof reader.result === 'string') {
        resolve(reader.result);
      } else {
        reject(new Error(`تعذر قراءة الملف: ${file.name}`));
      }
    };
    reader.onerror = () => reject(new Error(`فشل في قراءة الملف: ${file.name}`));
    reader.readAsDataURL(file);
  });

const readFileAsArrayBuffer = (file: File): Promise<ArrayBuffer> =>
  new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      if (reader.result instanceof ArrayBuffer) {
        resolve(reader.result);
      } else {
        reject(new Error(`تعذر قراءة ملف الإكسل: ${file.name}`));
      }
    };
    reader.onerror = () => reject(new Error(`فشل في قراءة ملف الإكسل: ${file.name}`));
    reader.readAsArrayBuffer(file);
  });

/**
 * Compresses and resizes large camera/WhatsApp images inside the browser
 * before sending to Vision AI so extraction is fast and token-efficient.
 */
const compressImageFile = async (file: File): Promise<{ dataUrl: string; bytes: number }> => {
  const rawDataUrl = await readFileAsDataUrl(file);
  if (typeof document === 'undefined' || typeof Image === 'undefined') {
    return { dataUrl: rawDataUrl, bytes: file.size };
  }

  return await new Promise(resolve => {
    const img = new Image();
    img.onload = () => {
      try {
        let { width, height } = img;
        if (width > MAX_IMAGE_DIMENSION || height > MAX_IMAGE_DIMENSION) {
          const ratio = Math.min(MAX_IMAGE_DIMENSION / width, MAX_IMAGE_DIMENSION / height);
          width = Math.max(1, Math.round(width * ratio));
          height = Math.max(1, Math.round(height * ratio));
        }

        const canvas = document.createElement('canvas');
        canvas.width = width;
        canvas.height = height;
        const ctx = canvas.getContext('2d');
        if (!ctx) {
          resolve({ dataUrl: rawDataUrl, bytes: file.size });
          return;
        }

        // Fill white background for transparent PNGs so OCR contrast stays crisp
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(0, 0, width, height);
        ctx.drawImage(img, 0, 0, width, height);

        const compressedUrl = canvas.toDataURL('image/jpeg', JPEG_QUALITY);
        const estimatedBytes = Math.round((compressedUrl.length * 3) / 4);
        resolve({ dataUrl: compressedUrl, bytes: estimatedBytes });
      } catch {
        resolve({ dataUrl: rawDataUrl, bytes: file.size });
      }
    };
    img.onerror = () => resolve({ dataUrl: rawDataUrl, bytes: file.size });
    img.src = rawDataUrl;
  });
};

const isSpreadsheetFile = (file: File): boolean => {
  const lower = file.name.toLowerCase();
  return (
    lower.endsWith('.xlsx') ||
    lower.endsWith('.xls') ||
    lower.endsWith('.csv') ||
    file.type.includes('spreadsheet') ||
    file.type.includes('excel') ||
    file.type === 'text/csv'
  );
};

const isPdfFile = (file: File): boolean =>
  file.type === 'application/pdf' || file.name.toLowerCase().endsWith('.pdf');

const isTextFile = (file: File): boolean =>
  file.type === 'text/plain' || file.name.toLowerCase().endsWith('.txt');

const readFileAsText = (file: File): Promise<string> =>
  new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      if (typeof reader.result === 'string') {
        resolve(reader.result);
      } else {
        reject(new Error(`تعذر قراءة الملف النصي: ${file.name}`));
      }
    };
    reader.onerror = () => reject(new Error(`فشل في قراءة الملف النصي: ${file.name}`));
    reader.readAsText(file, 'utf-8');
  });

/**
 * Extracts Arabic + English text from an invoice image inside the browser
 * via lazy-loaded Tesseract.js so DeepSeek (text/reasoning models) can parse it
 * with zero external vision API dependencies.
 */
type TesseractWorker = Awaited<ReturnType<(typeof import('tesseract.js'))['createWorker']>>;
let cachedOcrWorkerPromise: Promise<TesseractWorker> | null = null;

const getOcrWorker = async (): Promise<TesseractWorker> => {
  if (!cachedOcrWorkerPromise) {
    cachedOcrWorkerPromise = (async () => {
      const { createWorker } = await import('tesseract.js');
      // Use lightweight 4.0.0_fast (~2.5MB vs ~25MB best_int) for 5x-10x faster mobile/browser OCR
      return await createWorker(['ara', 'eng'], 1, {
        langPath: TESSERACT_FAST_LANG_PATH,
      });
    })().catch(err => {
      cachedOcrWorkerPromise = null;
      throw err;
    });
  }
  return cachedOcrWorkerPromise;
};

const extractTextFromImageOcr = async (dataUrl: string): Promise<string> => {
  if (typeof window === 'undefined') return '';
  try {
    const worker = await Promise.race([
      getOcrWorker(),
      new Promise<never>((_, reject) =>
        setTimeout(() => reject(new Error('انتهت مهلة تحميل محرك قراءة الصور (OCR)')), OCR_TIMEOUT_MS)
      ),
    ]);
    const {
      data: { text },
    } = await Promise.race([
      worker.recognize(dataUrl),
      new Promise<never>((_, reject) =>
        setTimeout(() => reject(new Error('استغرقت قراءة الصورة وقتاً طويلاً')), OCR_TIMEOUT_MS)
      ),
    ]);
    return (text || '').trim();
  } catch (err) {
    cachedOcrWorkerPromise = null;
    const detail = err instanceof Error ? err.message : String(err ?? '');
    throw new Error(
      `تعذر قراءة النص من الصورة عبر محرك OCR${detail ? ` (${detail})` : ''}. تأكد من اتصال الإنترنت ثم أعد المحاولة.`
    );
  }
};

/**
 * Best-effort embedded text extraction for text-based PDFs without heavy PDF.js workers.
 */
const extractEmbeddedPdfText = async (file: File): Promise<string> => {
  try {
    const buffer = await readFileAsArrayBuffer(file);
    const raw = new TextDecoder('latin1').decode(buffer);
    const matches = raw.match(/\(([^()\\]{2,200})\)/g);
    if (!matches || matches.length === 0) return '';
    const cleaned = matches
      .map(m => m.slice(1, -1).replace(/\\[nrt]/g, ' ').trim())
      .filter(s => s.length >= 2 && /[A-Za-z0-9\u0600-\u06FF]/.test(s))
      .join(' ');
    return cleaned.trim();
  } catch {
    return '';
  }
};

const parseSpreadsheetToText = async (file: File): Promise<string> => {
  const buffer = await readFileAsArrayBuffer(file);
  const XLSX = await loadXLSX();
  const workbook = XLSX.read(buffer, { type: 'array' });
  const sections: string[] = [];

  for (const sheetName of workbook.SheetNames.slice(0, 3)) {
    const sheet = workbook.Sheets[sheetName];
    if (!sheet) continue;
    const rawRows = XLSX.utils.sheet_to_json(sheet, {
      header: 1,
      defval: '',
      blankrows: false,
    }) as unknown as unknown[][];
    const nonEmpty = rawRows
      .filter(
        (row: unknown[]) =>
          Array.isArray(row) && row.some((cell: unknown) => String(cell ?? '').trim() !== '')
      )
      .slice(0, MAX_SPREADSHEET_ROWS);

    if (nonEmpty.length === 0) continue;
    const formatted = nonEmpty
      .map(
        (row: unknown[], idx: number) =>
          `${idx + 1} | ${row.map((c: unknown) => String(c ?? '').trim()).join(' | ')}`
      )
      .join('\n');
    sections.push(`--- Sheet: ${sheetName} ---\n${formatted}`);
  }

  if (sections.length === 0) {
    throw new Error(`الملف "${file.name}" لا يحتوي على صفوف بيانات قابلة للقراءة.`);
  }
  return sections.join('\n\n');
};

/**
 * Prepares one or more user-uploaded files (images, PDFs, or Excel/CSV spreadsheets)
 * for multimodal AI invoice extraction.
 */
export const prepareDocumentAssets = async (files: File[]): Promise<PreparedDocumentAsset[]> => {
  if (!files.length) {
    throw new Error('يرجى اختيار ملف واحد على الأقل للتحليل.');
  }

  const prepared: PreparedDocumentAsset[] = [];

  for (const file of files) {
    if (file.size > 20 * 1024 * 1024) {
      throw new Error(`حجم الملف "${file.name}" يتجاوز الحد الأقصى (20 ميجابايت).`);
    }

    if (isSpreadsheetFile(file)) {
      const textContent = await parseSpreadsheetToText(file);
      prepared.push({
        kind: 'spreadsheet',
        fileName: file.name,
        mimeType: file.type || 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        textContent,
        originalBytes: file.size,
        preparedBytes: textContent.length,
      });
    } else if (isTextFile(file)) {
      const textContent = (await readFileAsText(file)).trim();
      if (!textContent) {
        throw new Error(`الملف "${file.name}" فارغ ولا يحتوي على نص.`);
      }
      prepared.push({
        kind: 'text',
        fileName: file.name,
        mimeType: 'text/plain',
        textContent,
        originalBytes: file.size,
        preparedBytes: textContent.length,
      });
    } else if (isPdfFile(file)) {
      const dataUrl = await readFileAsDataUrl(file);
      const pdfText = await extractEmbeddedPdfText(file);
      prepared.push({
        kind: 'pdf',
        fileName: file.name,
        mimeType: 'application/pdf',
        dataUrl,
        ...(pdfText ? { textContent: pdfText } : {}),
        originalBytes: file.size,
        preparedBytes: file.size,
      });
    } else if (file.type.startsWith('image/') || /\.(png|jpe?g|webp|bmp|heic)$/i.test(file.name)) {
      const { dataUrl, bytes } = await compressImageFile(file);
      const ocrText = await extractTextFromImageOcr(dataUrl);
      prepared.push({
        kind: 'image',
        fileName: file.name,
        mimeType: 'image/jpeg',
        dataUrl,
        ...(ocrText ? { textContent: ocrText } : {}),
        originalBytes: file.size,
        preparedBytes: bytes,
      });
    } else {
      throw new Error(
        `صيغة الملف "${file.name}" غير مدعومة. الصيغ المدعومة: Excel/CSV، صور (JPG/PNG/WEBP)، PDF، أو ملف نصي TXT.`
      );
    }
  }

  return prepared;
};
