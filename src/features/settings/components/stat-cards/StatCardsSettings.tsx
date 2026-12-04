import React from 'react';
import { LayoutGrid } from 'lucide-react';
import { useStatCardsStore } from '../../statCardsStore';
import { useDeclutterStore } from '../../declutterStore';

export const StatCardsSettings: React.FC = () => {
  const hideOnPhone = useStatCardsStore(s => s.hideOnPhone);
  const setHideOnPhone = useStatCardsStore(s => s.setHideOnPhone);
  const declutter = useDeclutterStore(s => s.hideOnPhone);
  const setDeclutter = useDeclutterStore(s => s.setHideOnPhone);

  return (
    <div className="mx-auto max-w-2xl space-y-3 p-4" dir="rtl">
      <div className="flex items-center gap-2">
        <LayoutGrid size={16} className="text-blue-600" />
        <h2 className="text-sm font-bold text-[var(--app-text)]">البطاقات الإحصائية</h2>
      </div>
      <div className="flex items-center justify-between gap-3 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-3">
        <div className="min-w-0">
          <div className="text-xs font-bold text-[var(--app-text)]">
            إخفاء البطاقات الإحصائية في وضع الهاتف
          </div>
          <p className="mt-1 text-[10px] text-[var(--app-text-muted)]">
            يخفي بطاقات الإحصائيات من جميع الصفحات والتبويبات على الهاتف لتخفيف الازدحام. لا يؤثر
            على الحاسوب ولا على البيانات.
          </p>
        </div>
        <button
          type="button"
          role="switch"
          aria-checked={hideOnPhone}
          aria-label="إخفاء البطاقات الإحصائية في وضع الهاتف"
          onClick={() => {
            setHideOnPhone(!hideOnPhone);
          }}
          className={`relative h-6 w-11 shrink-0 rounded-full transition-colors ${
            hideOnPhone ? 'bg-blue-600' : 'bg-slate-300 dark:bg-slate-600'
          }`}
        >
          <span
            className={`absolute top-0.5 h-5 w-5 rounded-full bg-white shadow transition-all ${
              hideOnPhone ? 'right-0.5' : 'right-[1.375rem]'
            }`}
          />
        </button>
      </div>
      <div className="flex items-center justify-between gap-3 rounded-xl border border-[var(--app-border)] bg-[var(--app-surface)] p-3">
        <div className="min-w-0">
          <div className="text-xs font-bold text-[var(--app-text)]">
            إخفاء المكونات غير الضرورية في وضع الهاتف
          </div>
          <p className="mt-1 text-[10px] text-[var(--app-text-muted)]">
            يخفي أقسام التحليلات الثانوية في الرئيسية (التصنيفات، عروض الأسعار، شرائح العملاء،
            الأعلى أداءً، مقترحات المناقلات، التنبيهات، اقتراح الشراء، الأهداف) وأزرار تكبير
            وتصغير الجداول. لا يؤثر على الحاسوب ولا على البيانات.
          </p>
        </div>
        <button
          type="button"
          role="switch"
          aria-checked={declutter}
          aria-label="إخفاء المكونات غير الضرورية في وضع الهاتف"
          onClick={() => {
            setDeclutter(!declutter);
          }}
          className={`relative h-6 w-11 shrink-0 rounded-full transition-colors ${
            declutter ? 'bg-blue-600' : 'bg-slate-300 dark:bg-slate-600'
          }`}
        >
          <span
            className={`absolute top-0.5 h-5 w-5 rounded-full bg-white shadow transition-all ${
              declutter ? 'right-0.5' : 'right-[1.375rem]'
            }`}
          />
        </button>
      </div>
      <p className="text-[10px] text-[var(--app-text-muted)]">
        الحالة الحالية: {hideOnPhone ? 'مخفية على الهاتف' : 'ظاهرة في كل الصفحات'}
      </p>
    </div>
  );
};

export default StatCardsSettings;
