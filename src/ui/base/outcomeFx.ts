export type OutcomeFxKind = 'success' | 'sad';

export interface OutcomeFxDetail {
  kind: OutcomeFxKind;
  label: string;
}

export const OUTCOME_FX_EVENT = 'app:outcome-fx';

/** Plays a short celebratory (success) or somber (sad) animation. Visual only, no data logic. */
export const playOutcomeFx = (kind: OutcomeFxKind, label: string): void => {
  if (typeof window === 'undefined') return;
  window.dispatchEvent(new CustomEvent<OutcomeFxDetail>(OUTCOME_FX_EVENT, { detail: { kind, label } }));
};

/** Sale invoice saved: cash = celebration, credit (آجل) = somber. Drafts play nothing. */
export const playInvoiceFx = (status: string, invoiceType: string): void => {
  if (status === 'draft') return;
  if (invoiceType === 'credit') playOutcomeFx('sad', 'فاتورة آجلة');
  else playOutcomeFx('success', 'تم البيع بنجاح');
};

/** Voucher saved: receipt = celebration, payment = somber, transfer = nothing. */
export const playBondFx = (type: string): void => {
  if (type === 'receipt') playOutcomeFx('success', 'تم استلام المبلغ');
  else if (type === 'payment') playOutcomeFx('sad', 'تم صرف المبلغ');
};
