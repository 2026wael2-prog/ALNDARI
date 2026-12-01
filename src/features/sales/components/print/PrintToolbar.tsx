import React from 'react';
import { PrintStampToggle } from '@/ui/print/PrintStampToggle';
import { Printer, LayoutTemplate, Palette, QrCode, Download } from 'lucide-react';
import type { HeaderLayoutMode } from './PrintDocumentHeader';

interface PrintToolbarProps {
  layoutMode?: HeaderLayoutMode | undefined;
  onChangeLayout?: ((mode: HeaderLayoutMode) => void) | undefined;
  accentColor: string;
  onChangeAccentColor: (color: string) => void;
  /**
   * زر رمز الاستجابة السريعة. اختياري: رمز ZATCA خاص بالفواتير الضريبية،
   * وعروض الأسعار ليست كذلك، فتُمتنع بتمرير undefined بدل زر بلا وظيفة.
   */
  showQrCode?: boolean | undefined;
  onToggleQrCode?: (() => void) | undefined;
  onPrint: () => void;
  onExportPDF?: (() => void) | undefined;
  isExporting?: boolean | undefined;
  /** يعرض خيار «إضافة الختم» بجانب الطباعة (الفواتير فقط). */
  showStampToggle?: boolean | undefined;
}

const ACCENT_COLORS = [
  { label: 'كحلي ملكي', value: '#1F4E78' },
  { label: 'فاحم كلاسيكي', value: '#0f172a' },
  { label: 'زمردي رسمي', value: '#047857' },
  { label: 'نيلي أنيق', value: '#312e81' },
];

const LayoutSelector = ({
  layoutMode,
  onChangeLayout,
}: {
  layoutMode: HeaderLayoutMode;
  onChangeLayout: (mode: HeaderLayoutMode) => void;
}): React.ReactElement => (
  <div className="flex items-center gap-1.5 rounded-lg border border-slate-200 bg-white px-2 py-1 dark:border-slate-600 dark:bg-slate-700">
    <LayoutTemplate size={14} className="text-slate-500 dark:text-slate-400" />
    <span className="text-[11px] font-bold text-slate-700 dark:text-slate-200">الترويسة:</span>
    <select
      value={layoutMode}
      onChange={event => {
        onChangeLayout(event.target.value as HeaderLayoutMode);
      }}
      className="bg-transparent text-xs font-semibold text-slate-800 outline-none dark:text-slate-100"
    >
      <option value="modern-centered">عصري مركزي</option>
      <option value="classic-split">كلاسيكي مقسوم</option>
      <option value="full-banner">بانر صوري كامل</option>
    </select>
  </div>
);

const AccentColorPicker = ({
  accentColor,
  onChangeAccentColor,
}: {
  accentColor: string;
  onChangeAccentColor: (color: string) => void;
}): React.ReactElement => (
  <div className="flex items-center gap-1 rounded-lg border border-slate-200 bg-white px-2 py-1 dark:border-slate-600 dark:bg-slate-700">
    <Palette size={14} className="text-slate-500 dark:text-slate-400" />
    <div className="mr-1 flex items-center gap-1">
      {ACCENT_COLORS.map(color => (
        <button
          key={color.value}
          type="button"
          onClick={() => {
            onChangeAccentColor(color.value);
          }}
          className={`h-4 w-4 rounded-full transition-transform ${
            accentColor === color.value
              ? 'scale-125 ring-2 ring-blue-500 ring-offset-1'
              : 'opacity-70 hover:opacity-100'
          }`}
          style={{ backgroundColor: color.value }}
          title={color.label}
        />
      ))}
    </div>
  </div>
);

const QrToggle = ({
  showQrCode,
  onToggleQrCode,
}: {
  showQrCode: boolean | undefined;
  onToggleQrCode: () => void;
}): React.ReactElement => (
  <button
    type="button"
    onClick={onToggleQrCode}
    className={`flex items-center gap-1 rounded-lg border px-2 py-1 text-xs font-bold transition-colors ${
      showQrCode === true
        ? 'border-blue-300 bg-blue-50 text-blue-700 dark:border-blue-700 dark:bg-blue-900/30 dark:text-blue-300'
        : 'border-slate-200 bg-white text-slate-500 dark:border-slate-600 dark:bg-slate-700 dark:text-slate-400'
    }`}
    title="إظهار أو إخفاء رمز الاستجابة السريعة (QR)"
  >
    <QrCode size={13} />
    <span>رمز QR</span>
  </button>
);

const ToolbarActions = ({
  onPrint,
  onExportPDF,
  isExporting,
  showStampToggle,
}: {
  onPrint: () => void;
  onExportPDF?: (() => void) | undefined;
  isExporting: boolean;
  showStampToggle: boolean;
}): React.ReactElement => (
  <div className="flex w-full items-center gap-1.5 sm:w-auto sm:gap-2">
    {showStampToggle && <PrintStampToggle />}
    {onExportPDF !== undefined && (
      <button
        type="button"
        onClick={onExportPDF}
        disabled={isExporting}
        className="shadow-2xs flex flex-1 items-center justify-center gap-1 rounded-lg border border-slate-300 bg-white px-2.5 py-1.5 text-[11px] font-bold text-slate-700 hover:bg-slate-50 disabled:opacity-50 dark:border-slate-600 dark:bg-slate-700 dark:text-slate-200 dark:hover:bg-slate-600 sm:flex-none sm:px-3 sm:text-xs"
      >
        <Download size={13} />
        <span>{isExporting ? 'جاري التصدير...' : 'تحميل PDF'}</span>
      </button>
    )}
    <button
      type="button"
      onClick={onPrint}
      className="flex flex-1 items-center justify-center gap-1 rounded-lg bg-blue-600 px-3 py-1.5 text-[11px] font-black text-white shadow-xs transition-all hover:bg-blue-500 active:scale-95 sm:flex-none sm:px-4 sm:text-xs"
    >
      <Printer size={13} />
      <span>طباعة</span>
    </button>
  </div>
);

export const PrintToolbar: React.FC<PrintToolbarProps> = ({
  layoutMode,
  onChangeLayout,
  accentColor,
  onChangeAccentColor,
  showQrCode,
  onToggleQrCode,
  onPrint,
  onExportPDF,
  isExporting = false,
  showStampToggle = false,
}) => (
  <aside
    aria-label="خيارات وأدوات الطباعة"
    className="no-print shadow-2xs mb-2.5 flex flex-wrap items-center justify-between gap-1.5 rounded-xl border border-slate-200 bg-slate-50/90 p-2 backdrop-blur-sm dark:border-slate-700 dark:bg-slate-800/90 sm:mb-4 sm:gap-2.5 sm:p-2.5"
    dir="rtl"
  >
    <div className="flex flex-wrap items-center gap-1.5 sm:gap-2">
      {layoutMode !== undefined && onChangeLayout !== undefined && (
        <LayoutSelector layoutMode={layoutMode} onChangeLayout={onChangeLayout} />
      )}
      <AccentColorPicker accentColor={accentColor} onChangeAccentColor={onChangeAccentColor} />
      {onToggleQrCode !== undefined && (
        <QrToggle showQrCode={showQrCode} onToggleQrCode={onToggleQrCode} />
      )}
    </div>
    <ToolbarActions
      onPrint={onPrint}
      {...(onExportPDF !== undefined ? { onExportPDF } : {})}
      isExporting={isExporting}
      showStampToggle={showStampToggle}
    />
  </aside>
);
