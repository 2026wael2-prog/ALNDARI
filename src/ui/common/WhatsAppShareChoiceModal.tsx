import React, { useState, useEffect, useRef } from 'react';
import {
  X,
  FileText,
  MessageSquare,
  Phone,
  Copy,
  Check,
  Loader2,
  Send,
  Sparkles,
  Download,
  ExternalLink,
  Eye,
  ArrowRight,
  Paperclip,
  CheckCircle2,
  AlertCircle,
} from 'lucide-react';
import {
  sharePdfViaWhatsApp,
  shareTextViaWhatsApp,
  createPdfFile,
  downloadPdfBlob,
  openWhatsAppCleanChat,
  normalizeWhatsAppPhone,
  sanitizePdfFileName,
} from '@/core/utils/shareUtils';
import { useFeedbackStore } from '@/features/feedback/store';
import { useAuthStore } from '@/features/auth/store';
import { messagingApi } from '@/features/notifications/messagingApi';

export interface WhatsAppShareChoiceModalProps {
  isOpen: boolean;
  onClose: () => void;
  title: string;
  defaultPhone?: string | undefined;
  textMessage: string;
  pdfFileName: string;
  pdfCaption?: string | undefined;
  onGeneratePdfBlob: () => Promise<Blob>;
  /** Pauses background PDF pre-generation while parent async dependencies (e.g. balance) load. */
  pdfReadyTrigger?: boolean | undefined;
  /** Entity ID used when logging direct WhatsApp gateway sends. */
  referenceId?: string | undefined;
}

interface PreparedPdfState {
  blob: Blob;
  file: File;
  fileName: string;
  sizeKb: number;
}

const blobToBase64 = (blob: Blob): Promise<string> =>
  new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onloadend = () => {
      const result = typeof reader.result === 'string' ? reader.result : '';
      const commaIdx = result.indexOf(',');
      resolve(commaIdx >= 0 ? result.slice(commaIdx + 1) : result);
    };
    reader.onerror = () => reject(new Error('Failed to read PDF blob'));
    reader.readAsDataURL(blob);
  });

export const WhatsAppShareChoiceModal: React.FC<WhatsAppShareChoiceModalProps> = ({
  isOpen,
  onClose,
  title,
  defaultPhone = '',
  textMessage,
  pdfFileName,
  pdfCaption,
  onGeneratePdfBlob,
  pdfReadyTrigger = true,
  referenceId,
}) => {
  const { showToast } = useFeedbackStore();
  const companyId = useAuthStore(s => s.user?.company_id);
  const [phone, setPhone] = useState(defaultPhone);
  const [pdfStatus, setPdfStatus] = useState<'idle' | 'preparing' | 'ready' | 'error'>('idle');
  const [preparedPdf, setPreparedPdf] = useState<PreparedPdfState | null>(null);
  const [desktopDownloaded, setDesktopDownloaded] = useState(false);
  const [isSendingDirect, setIsSendingDirect] = useState(false);
  const [whatsappGatewayEnabled, setWhatsappGatewayEnabled] = useState(false);
  const [copied, setCopied] = useState(false);
  const [showTextPreview, setShowTextPreview] = useState(false);

  const generatePdfRef = useRef(onGeneratePdfBlob);
  generatePdfRef.current = onGeneratePdfBlob;

  useEffect(() => {
    if (isOpen) {
      setPhone(defaultPhone || '');
      setShowTextPreview(false);
      setCopied(false);
      setDesktopDownloaded(false);
    } else {
      setPdfStatus('idle');
      setPreparedPdf(null);
      setDesktopDownloaded(false);
    }
  }, [isOpen, defaultPhone]);

  // Safely check whether automated WhatsApp gateway is active without requiring QueryClientProvider
  useEffect(() => {
    let cancelled = false;
    if (!isOpen || !companyId) {
      setWhatsappGatewayEnabled(false);
      return;
    }
    void messagingApi
      .getConfig(companyId)
      .then(cfg => {
        if (!cancelled) {
          setWhatsappGatewayEnabled(Boolean(cfg?.whatsapp_enabled && cfg?.whatsapp_api_url));
        }
      })
      .catch(() => {
        if (!cancelled) setWhatsappGatewayEnabled(false);
      });
    return () => {
      cancelled = true;
    };
  }, [isOpen, companyId]);

  // Pre-generate PDF in the background on modal open so clicking "Send PDF" runs
  // navigator.share({ files }) synchronously inside the click's user activation window.
  useEffect(() => {
    if (!isOpen || !pdfReadyTrigger) return;
    let cancelled = false;

    const prepare = async () => {
      setPdfStatus('preparing');
      setPreparedPdf(null);
      await new Promise<void>(resolve => {
        requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(resolve, 120)));
      });
      if (cancelled) return;
      try {
        const blob = await generatePdfRef.current();
        if (cancelled) return;
        const safeName = sanitizePdfFileName(pdfFileName);
        const file = createPdfFile(blob, safeName);
        const sizeKb = Math.max(1, Math.round(blob.size / 1024));
        setPreparedPdf({ blob, file, fileName: safeName, sizeKb });
        setPdfStatus('ready');
      } catch {
        if (!cancelled) {
          setPdfStatus('error');
        }
      }
    };

    void prepare();
    return () => {
      cancelled = true;
    };
  }, [isOpen, pdfReadyTrigger, pdfFileName]);

  if (!isOpen) return null;

  const caption = pdfCaption || `مرفق ${title} بصيغة PDF`;

  const handleShareResult = (result: 'native' | 'aborted' | 'downloaded' | 'download_and_wa') => {
    if (result === 'native') {
      showToast('تم فتح نافذة مشاركة ملف الـ PDF بنجاح', 'success');
      onClose();
      return;
    }
    if (result === 'aborted') {
      return;
    }
    if (result === 'downloaded') {
      setDesktopDownloaded(true);
      showToast(
        'تم تنزيل ملف الـ PDF الملون — افتح محادثة العميل وأرفقه كملف PDF من 📎',
        'info'
      );
      return;
    }
    showToast('تم تنزيل ملف الـ PDF الملون وفتح واتساب — أرفق الملف في المحادثة', 'success');
    onClose();
  };

  const handleSendPdf = async () => {
    // CRITICAL: When preparedPdf is ready, invoke sharePdfViaWhatsApp IMMEDIATELY with zero awaits
    // before navigator.share({ files }) so mobile/desktop browsers preserve user gesture activation.
    if (preparedPdf) {
      const result = await sharePdfViaWhatsApp({
        blob: preparedPdf.blob,
        file: preparedPdf.file,
        fileName: preparedPdf.fileName,
        shareTitle: title,
        shareText: caption,
        phone,
        openWhatsAppOnDesktop: false,
      });
      handleShareResult(result);
      return;
    }

    // Retry generation on demand if pre-generation was still running or errored
    setPdfStatus('preparing');
    try {
      const blob = await generatePdfRef.current();
      const safeName = sanitizePdfFileName(pdfFileName);
      const file = createPdfFile(blob, safeName);
      const sizeKb = Math.max(1, Math.round(blob.size / 1024));
      setPreparedPdf({ blob, file, fileName: safeName, sizeKb });
      setPdfStatus('ready');

      const result = await sharePdfViaWhatsApp({
        blob,
        file,
        fileName: safeName,
        shareTitle: title,
        shareText: caption,
        phone,
        openWhatsAppOnDesktop: false,
      });
      handleShareResult(result);
    } catch {
      setPdfStatus('error');
      showToast('تعذر تجهيز ملف الـ PDF للمشاركة', 'error');
    }
  };

  const handleSendDirectGatewayPdf = async () => {
    const normalizedPhone = normalizeWhatsAppPhone(phone);
    if (normalizedPhone.length < 9) {
      showToast('يرجى إدخال رقم واتساب صالح للمستلم أولاً', 'error');
      return;
    }
    if (!companyId || !preparedPdf) return;
    setIsSendingDirect(true);
    try {
      const documentBase64 = await blobToBase64(preparedPdf.blob);
      const res = await messagingApi.sendDirectWhatsApp({
        companyId,
        toPhone: normalizedPhone,
        message: caption,
        eventType: 'share',
        ...(referenceId ? { referenceId } : {}),
        documentBase64,
        documentName: preparedPdf.fileName,
        mimeType: 'application/pdf',
      });
      if (res.ok) {
        showToast('تم إرسال ملف الـ PDF مباشرة إلى واتساب العميل بنجاح!', 'success');
        onClose();
      } else {
        showToast(res.error || 'تعذر إرسال ملف الـ PDF عبر بوابة واتساب', 'error');
      }
    } catch {
      showToast('حدث خطأ أثناء إرسال ملف الـ PDF عبر البوابة', 'error');
    } finally {
      setIsSendingDirect(false);
    }
  };

  const handlePreviewPdf = () => {
    if (!preparedPdf) return;
    const url = URL.createObjectURL(preparedPdf.blob);
    window.open(url, '_blank', 'noopener,noreferrer');
    setTimeout(() => URL.revokeObjectURL(url), 60_000);
  };

  const handleRedownloadPdf = () => {
    if (!preparedPdf) return;
    downloadPdfBlob(preparedPdf.blob, preparedPdf.fileName);
    showToast(`تم تنزيل ${preparedPdf.fileName}`, 'success');
  };

  const handleSendText = () => {
    shareTextViaWhatsApp(textMessage, phone);
    showToast('تم فتح واتساب بالرسالة النصية المنسقة', 'success');
    onClose();
  };

  const handleCopyText = async () => {
    try {
      await navigator.clipboard.writeText(textMessage);
      setCopied(true);
      showToast('تم نسخ النص إلى الحافظة', 'success');
      setTimeout(() => setCopied(false), 2000);
    } catch {
      showToast('تعذر نسخ النص', 'error');
    }
  };

  const isBusy = pdfStatus === 'preparing' || isSendingDirect;

  return (
    <div
      className="fixed inset-0 z-[70] flex items-end justify-center bg-slate-950/70 p-0 backdrop-blur-xs animate-in fade-in duration-150 sm:items-center sm:p-3"
      onClick={onClose}
    >
      <div
        className="max-h-[92dvh] w-full max-w-lg overflow-y-auto rounded-t-2xl border border-[var(--app-border)] bg-[var(--app-surface)] pb-[env(safe-area-inset-bottom)] text-[var(--app-text)] shadow-2xl sm:rounded-2xl sm:pb-0"
        onClick={e => e.stopPropagation()}
        dir="rtl"
      >
        {/* Header */}
        <div className="flex items-center justify-between border-b border-[var(--app-border)] bg-emerald-600 px-3.5 py-2.5 text-white sm:px-5 sm:py-3.5">
          <div className="flex items-center gap-2.5">
            <div className="flex h-9 w-9 items-center justify-center rounded-xl bg-white/15">
              <Send size={18} />
            </div>
            <div>
              <h3 className="text-sm font-black">إرسال عبر واتساب — {title}</h3>
              <p className="text-[11px] text-emerald-100">
                اختر الطريقة التي تفضل أن تصل للعميل (ملف PDF ملون أو نص)
              </p>
            </div>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="rounded-lg p-1.5 text-white/80 hover:bg-white/15 hover:text-white"
          >
            <X size={18} />
          </button>
        </div>

        {/* Body */}
        <div className="space-y-4 p-5">
          {/* Recipient Phone Input */}
          <div>
            <label className="mb-1.5 flex items-center gap-1.5 text-xs font-bold text-[var(--app-text-secondary)]">
              <Phone size={13} className="text-emerald-600" />
              <span>رقم واتساب المستلم (اختياري — اتركه فارغاً لاختيار المحادثة من واتساب)</span>
            </label>
            <input
              type="tel"
              dir="ltr"
              value={phone}
              onChange={e => setPhone(e.target.value)}
              placeholder="مثال: 96777xxxxxxx أو 9665xxxxxxxx"
              className="w-full rounded-xl px-3.5 py-2.5 font-mono text-sm font-bold"
            />
          </div>

          {desktopDownloaded && preparedPdf ? (
            /* Guided Desktop Attachment View (no misleading text-only fallback) */
            <div className="space-y-3 rounded-2xl border-2 border-blue-500/40 bg-blue-50/70 p-4 dark:bg-blue-950/30">
              <div className="flex items-start justify-between gap-2">
                <div className="flex items-center gap-2 text-blue-900 dark:text-blue-200">
                  <CheckCircle2 size={20} className="shrink-0 text-emerald-600" />
                  <div>
                    <h4 className="text-sm font-black">تم تنزيل ملف الـ PDF بنجاح</h4>
                    <p className="font-mono text-[11px] font-bold text-blue-700 dark:text-blue-300" dir="ltr">
                      {preparedPdf.fileName} ({preparedPdf.sizeKb} KB)
                    </p>
                  </div>
                </div>
                <button
                  type="button"
                  onClick={() => setDesktopDownloaded(false)}
                  className="inline-flex items-center gap-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-2 py-1 text-[11px] font-bold hover:bg-[var(--app-surface-hover)]"
                >
                  <ArrowRight size={12} />
                  <span>رجوع</span>
                </button>
              </div>

              <div className="rounded-xl border border-amber-300/60 bg-amber-50/90 p-2.5 text-[11px] leading-relaxed text-amber-900 dark:border-amber-700/50 dark:bg-amber-950/30 dark:text-amber-200">
                <div className="flex items-start gap-1.5">
                  <Paperclip size={14} className="mt-0.5 shrink-0 text-amber-600" />
                  <span>
                    متصفح الكمبيوتر لا يسمح بإرفاق الملفات تلقائياً داخل رابط واتساب. بعد فتح المحادثة، اضغط أيقونة المشبك <strong>📎 ← مستند (Document)</strong> واختر الملف من مجلد التنزيلات لإرساله كـ <strong>PDF</strong> وليس كنص.
                  </span>
                </div>
              </div>

              <button
                type="button"
                onClick={() => {
                  openWhatsAppCleanChat(phone);
                  onClose();
                }}
                className="flex w-full items-center justify-center gap-2 rounded-xl bg-emerald-600 px-4 py-2.5 text-sm font-black text-white shadow-sm transition-colors hover:bg-emerald-700"
              >
                <ExternalLink size={16} />
                <span>فتح محادثة العميل في واتساب</span>
              </button>

              <div className="grid grid-cols-2 gap-2">
                <button
                  type="button"
                  onClick={handlePreviewPdf}
                  className="flex items-center justify-center gap-1.5 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-2 text-xs font-bold hover:bg-[var(--app-surface-hover)]"
                >
                  <Eye size={14} className="text-blue-600" />
                  <span>معاينة الـ PDF</span>
                </button>
                <button
                  type="button"
                  onClick={handleRedownloadPdf}
                  className="flex items-center justify-center gap-1.5 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-2 text-xs font-bold hover:bg-[var(--app-surface-hover)]"
                >
                  <Download size={14} className="text-emerald-600" />
                  <span>إعادة تنزيل الـ PDF</span>
                </button>
              </div>
            </div>
          ) : (
            <>
              {/* Two Clear Choices */}
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                {/* Option 1: Professional Colored PDF with Company Header */}
                <button
                  type="button"
                  onClick={() => void handleSendPdf()}
                  disabled={isSendingDirect}
                  className="group relative flex flex-col items-start gap-2 rounded-2xl border-2 border-blue-600/80 bg-blue-50/70 p-4 text-right transition-all hover:bg-blue-100/80 hover:shadow-md active:scale-[0.99] disabled:opacity-60 dark:bg-blue-950/30 dark:hover:bg-blue-950/50"
                >
                  <div className="flex w-full items-center justify-between gap-1">
                    <span className="inline-flex items-center gap-1 rounded-full bg-blue-600 px-2 py-0.5 text-[10px] font-black text-white">
                      <Sparkles size={10} />
                      احترافي وملون
                    </span>
                    {pdfStatus === 'preparing' && (
                      <span className="inline-flex items-center gap-1 text-[10px] font-bold text-blue-700 dark:text-blue-300">
                        <Loader2 size={11} className="animate-spin" />
                        جاري التجهيز...
                      </span>
                    )}
                    {pdfStatus === 'ready' && preparedPdf && (
                      <span className="inline-flex items-center gap-1 rounded-full bg-emerald-100 px-1.5 py-0.5 text-[10px] font-bold text-emerald-700 dark:bg-emerald-950/50 dark:text-emerald-300">
                        <CheckCircle2 size={10} />
                        جاهز ({preparedPdf.sizeKb} KB)
                      </span>
                    )}
                    {pdfStatus === 'error' && (
                      <span className="inline-flex items-center gap-1 text-[10px] font-bold text-rose-600">
                        <AlertCircle size={10} />
                        أعد المحاولة
                      </span>
                    )}
                  </div>
                  <div className="flex items-center gap-2 text-blue-900 dark:text-blue-200">
                    {pdfStatus === 'preparing' ? (
                      <Loader2 size={20} className="animate-spin text-blue-600" />
                    ) : (
                      <FileText size={20} className="text-blue-600" />
                    )}
                    <span className="text-sm font-black">ملف PDF مع الهيدر</span>
                  </div>
                  <p className="text-[11px] leading-relaxed text-[var(--app-text-secondary)]">
                    تصميم منظم وملون يحمل شعار وهيدر الشركة الرسمي جاهز للطباعة والحفظ.
                  </p>
                </button>

                {/* Option 2: Formatted Text Message */}
                <button
                  type="button"
                  onClick={handleSendText}
                  disabled={isBusy}
                  className="group flex flex-col items-start gap-2 rounded-2xl border-2 border-emerald-600/70 bg-emerald-50/70 p-4 text-right transition-all hover:bg-emerald-100/80 hover:shadow-md active:scale-[0.99] disabled:opacity-60 dark:bg-emerald-950/30 dark:hover:bg-emerald-950/50"
                >
                  <span className="inline-flex items-center gap-1 rounded-full bg-emerald-600 px-2 py-0.5 text-[10px] font-black text-white">
                    سريع ومباشر
                  </span>
                  <div className="flex items-center gap-2 text-emerald-900 dark:text-emerald-200">
                    <MessageSquare size={20} className="text-emerald-600" />
                    <span className="text-sm font-black">رسالة نصية منسقة</span>
                  </div>
                  <p className="text-[11px] leading-relaxed text-[var(--app-text-secondary)]">
                    إرسال ملخص التفاصيل والمبالغ كنص منسق مباشرة داخل محادثة واتساب.
                  </p>
                </button>
              </div>

              {/* Optional Direct Gateway PDF Send (only when WhatsApp gateway is configured) */}
              {whatsappGatewayEnabled && preparedPdf && (
                <button
                  type="button"
                  onClick={() => void handleSendDirectGatewayPdf()}
                  disabled={isBusy}
                  className="flex w-full items-center justify-center gap-2 rounded-xl border border-emerald-500/40 bg-emerald-600 px-4 py-2.5 text-xs font-black text-white shadow-xs transition-colors hover:bg-emerald-700 disabled:opacity-50"
                >
                  {isSendingDirect ? (
                    <Loader2 size={15} className="animate-spin" />
                  ) : (
                    <Send size={15} />
                  )}
                  <span>إرسال ملف الـ PDF تلقائياً عبر بوابة واتساب المنشأة</span>
                </button>
              )}
            </>
          )}

          {/* Toggle Text Preview + Copy */}
          <div className="rounded-xl border border-[var(--app-border)] bg-[var(--app-bg)] p-3">
            <div className="flex items-center justify-between">
              <button
                type="button"
                onClick={() => setShowTextPreview(p => !p)}
                className="text-xs font-bold text-blue-700 hover:underline dark:text-blue-400"
              >
                {showTextPreview ? 'إخفاء معاينة النص' : 'معاينة الرسالة النصية قبل الإرسال'}
              </button>
              <button
                type="button"
                onClick={handleCopyText}
                className="inline-flex items-center gap-1 rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] px-2.5 py-1 text-[11px] font-bold hover:bg-[var(--app-surface-hover)]"
              >
                {copied ? <Check size={12} className="text-emerald-600" /> : <Copy size={12} />}
                <span>{copied ? 'تم النسخ' : 'نسخ النص'}</span>
              </button>
            </div>
            {showTextPreview && (
              <pre className="mt-2.5 max-h-40 overflow-y-auto whitespace-pre-wrap rounded-lg border border-[var(--app-border)] bg-[var(--app-surface)] p-2.5 font-sans text-xs leading-relaxed text-[var(--app-text)]">
                {textMessage}
              </pre>
            )}
          </div>
        </div>
      </div>
    </div>
  );
};

export default WhatsAppShareChoiceModal;
