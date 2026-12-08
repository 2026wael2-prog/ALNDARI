import {
  generateMultimodalAIContent,
  SMART_IMPORT_FAST_MODEL,
  SMART_IMPORT_PRO_MODEL,
  VISION_FAST_MODEL,
  VISION_PRO_MODEL,
  type AIMessageContentPart,
  type AIMultimodalMessage,
} from './core/provider';
import { prepareDocumentAssets } from '../smart-import/services/invoiceFilePreprocessor';
import { verifyExtractedInvoiceMath } from '../smart-import/services/invoiceMathVerifier';
import type {
  ExtractedInvoiceItem,
  ExtractedInvoiceResult,
  ExtractionQualityMode,
  ImportProgressStage,
  PreparedDocumentAsset,
} from '../smart-import/types';

export interface ParseDocumentOptions {
  qualityMode?: ExtractionQualityMode;
  onProgress?: (stage: ImportProgressStage) => void;
  /** Pre-prepared assets when re-running with Pro model without re-reading files */
  preparedAssets?: PreparedDocumentAsset[];
}

const INVOICE_SYSTEM_PROMPT = `أنت خبير محاسبة وقطع غيار سيارات متخصص في قراءة واستخراج فواتير المشتريات العربية والإنجليزية بدقة 100% (مطبوعة أو بخط اليد أو Excel).
أعد النتيجة بصيغة JSON صالحة وحصرية دون أي نص إضافي أو علامات Markdown وفق المخطط التالي بالضبط:
{
  "supplierName": "اسم المورد الكامل كما يظهر في ترويسة الفاتورة أو فارغ",
  "supplierPhone": "رقم هاتف المورد إن وجد أو فارغ",
  "invoiceNumber": "رقم الفاتورة إن وجد أو فارغ",
  "issueDate": "تاريخ الفاتورة بصيغة YYYY-MM-DD إن وجد أو فارغ",
  "paymentMethod": "cash أو credit",
  "currency": "SAR أو YER أو OMR أو USD (الافتراضي SAR؛ إذا كانت الأسعار بالآلاف الكبيرة مثل 15000 أو 45000 أو ذُكر ريال يمني/ر.ي فاجعلها YER)",
  "subtotal": 0,
  "discount": 0,
  "tax": 0,
  "grandTotal": 0,
  "notes": "أي ملاحظات هامة على الفاتورة أو فارغ",
  "items": [
    {
      "name": "اسم القطعة الواضح باللغة العربية أو الإنجليزية",
      "partNumber": "رقم القطعة المصنعي OEM إن وجد وإلا فارغ (لا تضعه داخل الكمية أو السعر)",
      "brand": "الشركة الصانعة / الماركة مثل TOYOTA, DENSO, KYB, أصلي, تجاري إن وجدت وإلا فارغ",
      "size": "المقاس أو الموديل إن وجد وإلا فارغ",
      "quantity": 1,
      "unitPrice": 0,
      "discount": 0,
      "lineTotal": 0,
      "confidence": 0.95
    }
  ]
}

قواعد صارمة لا يجوز مخالفتها:
1. حوّل جميع الأرقام العربية الشرقية (٠١٢٣٤٥٦٧٨٩) إلى أرقام إنجليزية (0-9).
2. لا تدمج صف الإجمالي النهائي أو الضريبة أو الخصم العام كـ "صنف" داخل مصفوفة items.
3. تأكد حسابياً لكل سطر أن quantity * unitPrice - discount ≈ lineTotal. إذا كان السعر غير مكتوب ولكن الإجمالي والكمية موجودان فاحسب unitPrice = lineTotal / quantity.
4. إذا وُجدت عدة صفحات لنفس الفاتورة، ادمج كل الأصناف بالترتيب في مصفوفة items واحدة دون تكرار.
5. قيّم confidence لكل سطر بين 0.0 و 1.0 بصدق (أقل من 0.75 للخط اليدوي غير الواضح أو الرقم المشكوك فيه).`;

const INVENTORY_SYSTEM_PROMPT = `أنت خبير مخزون وقطع غيار سيارات. استخرج قائمة الأصناف من الصورة أو ملف الإكسل بصيغة JSON صالحة وحصرية وفق نفس المخطط:
{
  "supplierName": "",
  "currency": "SAR",
  "grandTotal": 0,
  "items": [
    {
      "name": "اسم الصنف",
      "partNumber": "رقم القطعة",
      "brand": "الشركة الصانعة",
      "quantity": 1,
      "unitPrice": 0,
      "discount": 0,
      "lineTotal": 0,
      "confidence": 0.95
    }
  ]
}`;

const toAsciiDigits = (input: string): string =>
  input
    .replace(/[٠-٩]/g, d => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/[۰-۹]/g, d => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)));

const toSafeNumber = (val: unknown, fallback = 0): number => {
  if (typeof val === 'number') return Number.isFinite(val) ? val : fallback;
  if (typeof val === 'string') {
    const cleaned = toAsciiDigits(val).replace(/[,،\s]/g, '');
    const parsed = Number(cleaned);
    return Number.isFinite(parsed) ? parsed : fallback;
  }
  return fallback;
};

const normalizeIsoDate = (raw: unknown): string | undefined => {
  if (typeof raw !== 'string') return undefined;
  const cleaned = toAsciiDigits(raw).trim().replace(/[/\\._\s]+/g, '-');
  if (/^\d{4}-\d{1,2}-\d{1,2}$/.test(cleaned)) {
    const [y, m, d] = cleaned.split('-');
    return `${y}-${m!.padStart(2, '0')}-${d!.padStart(2, '0')}`;
  }
  if (/^\d{1,2}-\d{1,2}-\d{4}$/.test(cleaned)) {
    const [d, m, y] = cleaned.split('-');
    return `${y}-${m!.padStart(2, '0')}-${d!.padStart(2, '0')}`;
  }
  return undefined;
};

const normalizeCurrency = (raw: unknown): string => {
  const upper = String(raw ?? 'SAR').trim().toUpperCase();
  if (upper.includes('YER') || upper.includes('يمني') || upper.includes('ر.ي')) return 'YER';
  if (upper.includes('OMR') || upper.includes('عماني')) return 'OMR';
  if (upper.includes('USD') || upper.includes('دولار') || upper === '$') return 'USD';
  return 'SAR';
};

export const extractJsonFromAIResponse = (rawText: string): Record<string, unknown> => {
  const trimmed = rawText.trim();
  // 1. Direct parse
  try {
    return JSON.parse(trimmed) as Record<string, unknown>;
  } catch {
    // continue
  }

  // 2. Strip ```json ... ``` fences
  const fenceMatch = /```(?:json)?\s*([\s\S]*?)```/i.exec(trimmed);
  if (fenceMatch?.[1]) {
    try {
      return JSON.parse(fenceMatch[1].trim()) as Record<string, unknown>;
    } catch {
      // continue
    }
  }

  // 3. Slice outermost { ... }
  const firstBrace = trimmed.indexOf('{');
  const lastBrace = trimmed.lastIndexOf('}');
  if (firstBrace >= 0 && lastBrace > firstBrace) {
    const slice = trimmed.slice(firstBrace, lastBrace + 1);
    return JSON.parse(slice) as Record<string, unknown>;
  }

  throw new Error('تعذر قراءة استجابة الذكاء الاصطناعي بصيغة منظمة. جرّب إعادة التحليل بوضع الدقة القصوى.');
};

const normalizeExtractedItems = (rawItems: unknown): ExtractedInvoiceItem[] => {
  if (!Array.isArray(rawItems)) return [];

  return rawItems
    .map((entry, idx): ExtractedInvoiceItem | null => {
      if (!entry || typeof entry !== 'object') return null;
      const r = entry as Record<string, unknown>;
      const name = String(r.name ?? r.description ?? r.product_name ?? '').trim();
      const partNumber = toAsciiDigits(String(r.partNumber ?? r.part_number ?? r.sku ?? '')).trim();
      const brand = String(r.brand ?? r.manufacturer ?? '').trim();
      const size = String(r.size ?? '').trim();

      if (!name && !partNumber) return null;

      let quantity = toSafeNumber(r.quantity ?? r.stock_quantity, 1);
      if (quantity <= 0) quantity = 1;
      let unitPrice = Math.max(0, toSafeNumber(r.unitPrice ?? r.unit_price ?? r.cost_price, 0));
      const discount = Math.max(0, toSafeNumber(r.discount, 0));
      let lineTotal = Math.max(0, toSafeNumber(r.lineTotal ?? r.line_total ?? r.total, 0));

      if (unitPrice === 0 && lineTotal > 0 && quantity > 0) {
        unitPrice = Math.round(((lineTotal + discount) / quantity) * 10000) / 10000;
      } else if (lineTotal === 0 && unitPrice > 0) {
        lineTotal = Math.round(Math.max(0, quantity * unitPrice - discount) * 100) / 100;
      }

      const rawConf = toSafeNumber(r.confidence, 0.9);
      const confidence = Math.max(0.1, Math.min(1, rawConf > 1 ? rawConf / 100 : rawConf));

      return {
        id: `ai-item-${Date.now()}-${String(idx)}`,
        name: name || partNumber,
        brand,
        partNumber,
        ...(size ? { size } : {}),
        quantity,
        stock_quantity: quantity,
        unitPrice,
        cost_price: unitPrice,
        discount,
        lineTotal,
        confidence,
        matchStatus: 'new',
      };
    })
    .filter((item): item is ExtractedInvoiceItem => item !== null);
};

const hasVisualAssets = (assets: PreparedDocumentAsset[]): boolean =>
  assets.some(a => (a.kind === 'image' || a.kind === 'pdf') && Boolean(a.dataUrl));

const buildMessages = (
  assets: PreparedDocumentAsset[],
  mode: 'invoice' | 'inventory',
  useVision: boolean
): AIMultimodalMessage[] => {
  const systemPrompt = mode === 'invoice' ? INVOICE_SYSTEM_PROMPT : INVENTORY_SYSTEM_PROMPT;

  if (useVision) {
    const userParts: AIMessageContentPart[] = [
      {
        type: 'text',
        text:
          mode === 'invoice'
            ? `استخرج كافة بيانات وأصناف فاتورة المشتريات من الملفات المرفقة (${assets.length} ملف/صفحة) بدقة محاسبية عالية وأعد JSON فقط:`
            : `استخرج قائمة الأصناف والكميات والتكاليف من الملفات المرفقة (${assets.length} ملف) وأعد JSON فقط:`,
      },
    ];

    for (const asset of assets) {
      if ((asset.kind === 'spreadsheet' || asset.kind === 'text') && asset.textContent) {
        userParts.push({
          type: 'text',
          text: `محتوى الملف (${asset.fileName}):\n${asset.textContent}`,
        });
      } else if (asset.dataUrl) {
        userParts.push({
          type: 'image_url',
          image_url: {
            url: asset.dataUrl,
            detail: 'high',
          },
        });
      }
    }

    return [
      { role: 'system', content: systemPrompt },
      { role: 'user', content: userParts },
    ];
  }

  // Pure text / Excel / CSV path -> DeepSeek (deepseek-chat / deepseek-reasoner)
  const sections: string[] = [
    mode === 'invoice'
      ? `استخرج كافة بيانات وأصناف فاتورة المشتريات من الجداول/النصوص المرفقة (${assets.length} ملف) بدقة محاسبية عالية وأعد JSON فقط:`
      : `استخرج قائمة الأصناف والكميات والتكاليف من الجداول/النصوص المرفقة (${assets.length} ملف) وأعد JSON فقط:`,
  ];

  for (const asset of assets) {
    if (asset.textContent && asset.textContent.trim().length > 0) {
      sections.push(`--- ${asset.fileName} ---\n${asset.textContent.trim()}`);
    }
  }

  return [
    { role: 'system', content: systemPrompt },
    { role: 'user', content: sections.join('\n\n') },
  ];
};

export const documentAiService = {
  /**
   * Hybrid AI invoice extraction engine:
   * - Images / PDFs -> Gemini 2.5 Flash/Pro Vision (direct multimodal reading, 98%+ Arabic OCR accuracy)
   * - Excel / CSV / Text -> DeepSeek V3 (deepseek-chat) / R1 (deepseek-reasoner)
   */
  parseDocuments: async (
    files: File[],
    mode: 'invoice' | 'inventory',
    options?: ParseDocumentOptions
  ): Promise<{ result: ExtractedInvoiceResult; assets: PreparedDocumentAsset[] }> => {
    const startTime = performance.now();
    const qualityMode: ExtractionQualityMode = options?.qualityMode ?? 'fast';

    options?.onProgress?.('preprocessing');
    const assets = options?.preparedAssets ?? (await prepareDocumentAssets(files));

    const useVision = hasVisualAssets(assets);
    const model = useVision
      ? qualityMode === 'high_accuracy'
        ? VISION_PRO_MODEL
        : VISION_FAST_MODEL
      : qualityMode === 'high_accuracy'
        ? SMART_IMPORT_PRO_MODEL
        : SMART_IMPORT_FAST_MODEL;

    options?.onProgress?.('extracting');
    const messages = buildMessages(assets, mode, useVision);
    const rawResponse = await generateMultimodalAIContent(messages, {
      model,
      jsonMode: useVision || qualityMode !== 'high_accuracy',
      temperature: 0.05,
      maxTokens: 8192,
      taskType: mode === 'invoice' ? 'purchase_invoice_extract' : 'inventory_sheet_extract',
    });

    options?.onProgress?.('verifying');
    const parsed = extractJsonFromAIResponse(rawResponse);
    const rawItems = normalizeExtractedItems(parsed.items);

    const discount = Math.max(0, toSafeNumber(parsed.discount, 0));
    const tax = Math.max(0, toSafeNumber(parsed.tax, 0));
    const rawGrand = parsed.grandTotal ?? parsed.grand_total ?? parsed.total;
    const grandTotal =
      rawGrand !== undefined && rawGrand !== null && toSafeNumber(rawGrand, 0) > 0
        ? toSafeNumber(rawGrand, 0)
        : null;

    const { verifiedItems, mathCheck, warnings } = verifyExtractedInvoiceMath(rawItems, {
      documentGrandTotal: grandTotal,
      invoiceDiscount: discount,
      invoiceTax: tax,
    });

    const paymentRaw = String(parsed.paymentMethod ?? parsed.payment_method ?? '').toLowerCase();
    const paymentMethod: 'cash' | 'credit' | undefined =
      paymentRaw === 'credit' || paymentRaw.includes('آجل') || paymentRaw.includes('اجل')
        ? 'credit'
        : paymentRaw === 'cash' || paymentRaw.includes('نقد')
          ? 'cash'
          : undefined;

    const supplierPhone = toAsciiDigits(String(parsed.supplierPhone ?? parsed.supplier_phone ?? '')).trim();
    const invoiceNumber = toAsciiDigits(String(parsed.invoiceNumber ?? parsed.invoice_number ?? '')).trim();
    const issueDate = normalizeIsoDate(parsed.issueDate ?? parsed.issue_date);
    const notes = String(parsed.notes ?? '').trim();

    const result: ExtractedInvoiceResult = {
      items: verifiedItems,
      supplierName: String(parsed.supplierName ?? parsed.supplier_name ?? '').trim(),
      ...(supplierPhone ? { supplierPhone } : {}),
      ...(invoiceNumber ? { invoiceNumber } : {}),
      ...(issueDate ? { issueDate } : {}),
      ...(paymentMethod ? { paymentMethod } : {}),
      currency: normalizeCurrency(parsed.currency),
      subtotal: toSafeNumber(parsed.subtotal, mathCheck.linesSum),
      discount,
      tax,
      grandTotal,
      ...(notes ? { notes } : {}),
      modelUsed: model,
      processingMs: Math.round(performance.now() - startTime),
      mathCheck,
      warnings,
    };

    return { result, assets };
  },

  /** Backward-compatible single-file wrapper */
  parseDocument: async (
    file: File,
    mode: 'invoice' | 'inventory',
    options?: ParseDocumentOptions
  ): Promise<ExtractedInvoiceResult> => {
    const { result } = await documentAiService.parseDocuments([file], mode, options);
    return result;
  },
};
