import type React from 'react';
import { useState } from 'react';
import { buildWhatsAppLink, buildWhatsAppWebLink } from '../../../../../core/utils/whatsapp';
import { isMobileShareDevice } from '../../../../../core/utils/shareUtils';
import { formatLocalDate } from '../../../../../core/utils/dateUtils';
import { messagingApi } from '../../../../notifications/messagingApi';
import type { Party } from '../../../types';
import { formatToPhone, notifyDirectSendFailure } from './statementWhatsAppUtils';

interface ClipboardCapabilities {
  clipboard?: {
    write?: ((items: ClipboardItem[]) => Promise<void>) | undefined;
  };
}

interface ClipboardItemGlobal {
  ClipboardItem?: typeof ClipboardItem | undefined;
}

export interface StatementDirectSendParams {
  party: Party;
  companyNameAr: string;
  phone: string;
  isValidPhone: boolean;
  whatsappGatewayEnabled?: boolean | undefined;
  whatsappMessage: string;
  gridImageRef: React.RefObject<HTMLDivElement | null>;
  setCopiedType: React.Dispatch<React.SetStateAction<'text' | 'image' | null>>;
  showToast: (msg: string, type: 'success' | 'error' | 'info' | 'warning') => void;
}

const buildBestWhatsAppChatUrl = (phone: string, message: string): string =>
  isMobileShareDevice()
    ? buildWhatsAppLink(phone, message)
    : buildWhatsAppWebLink(phone, message);

const openDirectWhatsAppChat = (
  phone: string,
  message: string,
  preOpenedWindow?: Window | null
): void => {
  const url = buildBestWhatsAppChatUrl(phone, message);
  if (preOpenedWindow && !preOpenedWindow.closed) {
    preOpenedWindow.location.href = url;
  } else {
    window.open(url, '_blank', 'noopener,noreferrer');
  }
};

export const useStatementDirectSendHandlers = (params: StatementDirectSendParams) => {
  const [isSendingDirect, setIsSendingDirect] = useState(false);

  const handleSendDirectUltraMsg = async (): Promise<void> => {
    if (!params.isValidPhone) {
      params.showToast('يرجى التأكد من صحة رقم العميل أولاً', 'error');
      return;
    }

    const willUseGateway = Boolean(params.whatsappGatewayEnabled && params.party.company_id);
    if (!willUseGateway) {
      openDirectWhatsAppChat(params.phone, params.whatsappMessage);
      params.showToast('تم فتح محادثة العميل في واتساب مباشرة — اضغط إرسال لإتمام العملية', 'success');
      return;
    }

    setIsSendingDirect(true);
    try {
      const sendRes = await messagingApi.sendDirectWhatsApp({
        companyId: params.party.company_id!,
        toPhone: formatToPhone(params.phone),
        message: params.whatsappMessage,
        eventType: 'share',
        referenceId: params.party.id,
      });

      if (sendRes.ok) {
        params.showToast('تم إرسال كشف الحساب مباشرة للعميل عبر واتساب المنشأة الرسمي! ✨', 'success');
      } else {
        notifyDirectSendFailure(
          sendRes.error,
          'تعذر الإرسال عبر البوابة — تم فتح محادثة العميل مباشرة',
          params.showToast
        );
        openDirectWhatsAppChat(params.phone, params.whatsappMessage);
      }
    } catch {
      openDirectWhatsAppChat(params.phone, params.whatsappMessage);
      params.showToast('تم فتح محادثة العميل في واتساب مباشرة', 'info');
    } finally {
      setIsSendingDirect(false);
    }
  };

  const handleSendGridImageDirectUltraMsg = async (): Promise<void> => {
    if (!params.gridImageRef.current || !params.isValidPhone) {
      params.showToast('يرجى التأكد من صحة رقم العميل أولاً', 'error');
      return;
    }

    const willUseGateway = Boolean(params.whatsappGatewayEnabled && params.party.company_id);
    const preOpenedWindow =
      !willUseGateway && !isMobileShareDevice() ? window.open('about:blank', '_blank') : null;
    const caption = `كشف حساب معتمد للعميل: ${params.party.name} — ${params.companyNameAr}`;

    setIsSendingDirect(true);
    try {
      const html2canvas = (await import('html2canvas')).default;
      const canvas = await html2canvas(params.gridImageRef.current, {
        scale: 2,
        useCORS: true,
        backgroundColor: '#ffffff',
      });

      if (willUseGateway && params.party.company_id) {
        const sendRes = await messagingApi.sendDirectWhatsApp({
          companyId: params.party.company_id,
          toPhone: formatToPhone(params.phone),
          message: caption,
          eventType: 'share',
          referenceId: params.party.id,
          imageBase64: canvas.toDataURL('image/png'),
        });

        if (sendRes.ok) {
          params.showToast('تم إرسال صورة كشف الحساب مباشرة لواتساب العميل بنجاح! 📸', 'success');
          return;
        }
        notifyDirectSendFailure(
          sendRes.error,
          'تعذر الإرسال عبر البوابة — جاري فتح محادثة العميل مباشرة',
          params.showToast
        );
      }

      // Fallback / direct desktop & mobile flow: copy PNG to clipboard (or download) + open customer chat directly
      const blob = await new Promise<Blob | null>(resolve => canvas.toBlob(resolve, 'image/png'));
      let copiedToClipboard = false;
      if (blob) {
        const clipboardApi = (navigator as ClipboardCapabilities).clipboard;
        const clipboardItemCtor = (globalThis as ClipboardItemGlobal).ClipboardItem;
        if (clipboardItemCtor !== undefined && clipboardApi?.write !== undefined) {
          try {
            await clipboardApi.write([new clipboardItemCtor({ 'image/png': blob })]);
            copiedToClipboard = true;
            params.setCopiedType('image');
            setTimeout(() => params.setCopiedType(null), 3000);
          } catch {
            // Fall through to PNG download below
          }
        }
        if (!copiedToClipboard) {
          const a = document.createElement('a');
          a.href = canvas.toDataURL('image/png');
          a.download = `كشف_حساب_${params.party.name.replace(/\s+/g, '_')}_${formatLocalDate()}.png`;
          document.body.appendChild(a);
          a.click();
          document.body.removeChild(a);
        }
      }

      openDirectWhatsAppChat(params.phone, caption, preOpenedWindow);
      params.showToast(
        copiedToClipboard
          ? 'تم نسخ صورة الكشف وفتح محادثة العميل في واتساب مباشرة — اضغط Ctrl+V للإرسال'
          : 'تم تنزيل صورة الكشف وفتح محادثة العميل في واتساب مباشرة — أرفق الصورة في المحادثة',
        'success'
      );
    } catch {
      if (preOpenedWindow && !preOpenedWindow.closed) {
        preOpenedWindow.close();
      }
      params.showToast('حدث خطأ أثناء تجهيز صورة الكشف', 'error');
    } finally {
      setIsSendingDirect(false);
    }
  };

  const handleCopyText = async (): Promise<void> => {
    await navigator.clipboard.writeText(params.whatsappMessage);
    params.setCopiedType('text');
    setTimeout(() => {
      params.setCopiedType(null);
    }, 2500);
    params.showToast('تم نسخ نص الرسالة للحافظة بنجاح', 'success');
  };

  const handleOpenWhatsAppWeb = (): void => {
    if (!params.isValidPhone) {
      params.showToast('يرجى التأكد من إدخال رقم هاتف صالح للعميل', 'error');
      return;
    }
    window.open(
      buildWhatsAppWebLink(params.phone, params.whatsappMessage),
      '_blank',
      'noopener,noreferrer'
    );
  };

  const handleOpenWhatsAppApp = (): void => {
    if (!params.isValidPhone) {
      params.showToast('يرجى التأكد من إدخال رقم هاتف صالح للعميل', 'error');
      return;
    }
    window.open(
      buildWhatsAppLink(params.phone, params.whatsappMessage),
      '_blank',
      'noopener,noreferrer'
    );
  };

  return {
    isSendingDirect,
    handleSendDirectUltraMsg,
    handleSendGridImageDirectUltraMsg,
    handleCopyText,
    handleOpenWhatsAppWeb,
    handleOpenWhatsAppApp,
  };
};
