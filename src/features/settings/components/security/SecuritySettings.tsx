import React, { useMemo, useState } from 'react';
import { useForm } from 'react-hook-form';
import { zodResolver } from '@hookform/resolvers/zod';
import { z } from 'zod';
import { ShieldCheck, Key, Smartphone, LogOut, CheckCircle2, Loader2 } from 'lucide-react';
import Button from '../../../../ui/base/Button';
import Input from '../../../../ui/base/Input';
import { ConfirmModal } from '../../../../ui/base/ConfirmModal';
import { usePasswordChange, useTerminateSessions } from '../../../auth/hooks';
import { useI18nStore } from '@/lib/i18nStore';
import { useFeedbackStore } from '../../../feedback/store';

interface SecurityFormValues {
  currentPassword: string;
  newPassword: string;
  confirmPassword: string;
}

const SecuritySettings: React.FC = () => {
  const { dictionary: t } = useI18nStore();
  const { showToast } = useFeedbackStore();

  const securitySchema = useMemo(
    () =>
      z
        .object({
          currentPassword: z
            .string()
            .min(1, t.current_password_required || 'كلمة المرور الحالية مطلوبة'),
          newPassword: z
            .string()
            .min(8, t.password_min_8 || 'يجب أن تكون كلمة المرور 8 أحرف على الأقل'),
          confirmPassword: z
            .string()
            .min(1, t.confirm_password_required || 'تأكيد كلمة المرور مطلوب'),
        })
        .refine(data => data.newPassword === data.confirmPassword, {
          message: t.passwords_not_match || 'كلمتا المرور غير متطابقتين',
          path: ['confirmPassword'],
        }),
    [t]
  );

  const {
    register,
    handleSubmit,
    formState: { errors },
    watch,
    reset,
  } = useForm<SecurityFormValues>({
    resolver: zodResolver(securitySchema),
    defaultValues: { currentPassword: '', newPassword: '', confirmPassword: '' },
  });
  const { changePassword, isLoading, error: changeError } = usePasswordChange();
  const {
    terminateOthers,
    isLoading: isTerminatingSessions,
    error: terminateError,
  } = useTerminateSessions();
  const [isConfirmOpen, setIsConfirmOpen] = useState(false);

  const newPasswordValue = watch('newPassword') || '';

  const getPasswordStrength = (pwd: string) => {
    if (!pwd) return { score: 0, label: '', color: '' };
    let score = 0;
    if (pwd.length >= 8) score += 1;
    if (/[A-Z]/.test(pwd) || /[a-z]/.test(pwd)) score += 1;
    if (/[0-9]/.test(pwd)) score += 1;
    if (/[^A-Za-z0-9]/.test(pwd)) score += 1;

    if (score <= 1) {
      return { score: 1, label: t.password_weak || 'ضعيفة', color: 'bg-rose-500 text-rose-600' };
    }
    if (score <= 3) {
      return {
        score: 2,
        label: t.password_medium || 'متوسطة',
        color: 'bg-amber-500 text-amber-600',
      };
    }
    return {
      score: 3,
      label: t.password_strong || 'قوية جداً',
      color: 'bg-emerald-500 text-emerald-600',
    };
  };

  const strength = getPasswordStrength(newPasswordValue);

  const onSubmit = async (values: SecurityFormValues) => {
    const success = await changePassword(values.newPassword);
    if (success) {
      reset();
      showToast(t.password_updated_success || 'تم تحديث كلمة المرور بنجاح', 'success');
    }
  };

  const handleConfirmTerminate = async () => {
    const ok = await terminateOthers();
    setIsConfirmOpen(false);
    if (ok) {
      showToast(
        t.sessions_terminated_success || 'تم تسجيل الخروج بنجاح من كافة الأجهزة الأخرى',
        'success'
      );
    }
  };

  return (
    <section className="animate-in fade-in space-y-4 duration-300" dir="rtl">
      {/* Unified ERP Section Header (RTL right-aligned, matches CompanyProfile & FinancialSettings) */}
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-slate-200 pb-3 dark:border-slate-800">
        <div className="flex items-center gap-3">
          <div className="rounded-xl bg-blue-600 p-2 text-white shadow-sm shadow-blue-500/20">
            <ShieldCheck size={20} />
          </div>
          <div>
            <h2 className="text-sm font-extrabold text-slate-900 dark:text-white md:text-base">
              {t.security_privacy || 'الأمان وحماية الحساب'}
            </h2>
            <p className="mt-0.5 text-[11px] font-bold text-slate-500 dark:text-slate-400">
              {t.security_privacy_desc || 'إدارة كلمة المرور والمصادقة الثنائية وإنهاء الجلسات النشطة'}
            </p>
          </div>
        </div>
        <span className="inline-flex items-center gap-1.5 rounded-lg border border-emerald-200 bg-emerald-50 px-2.5 py-1 text-[11px] font-bold text-emerald-700 dark:border-emerald-900/40 dark:bg-emerald-950/30 dark:text-emerald-300">
          <CheckCircle2 size={13} />
          حماية الجلسة نشطة
        </span>
      </div>

      {/* Balanced 12-column Grid */}
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-12">
        {/* Password Management Card */}
        <form
          onSubmit={handleSubmit(onSubmit)}
          className="flex flex-col justify-between space-y-4 rounded-2xl border border-slate-200 bg-[var(--app-surface)] p-5 shadow-xs dark:border-slate-800 lg:col-span-7"
        >
          <div className="space-y-4">
            <div className="flex items-center justify-between border-b border-slate-100 pb-2.5 dark:border-slate-800">
              <div className="flex items-center gap-2">
                <span className="h-4 w-1 rounded-full bg-blue-600" />
                <h3 className="text-xs font-extrabold text-slate-800 dark:text-slate-100">
                  {t.change_password || 'تغيير كلمة المرور'}
                </h3>
              </div>
              <Key size={15} className="text-blue-600" />
            </div>

            <Input
              label={t.current_password || 'كلمة المرور الحالية'}
              type="password"
              dir="ltr"
              variant="micro"
              {...register('currentPassword')}
              error={errors.currentPassword?.message}
            />

            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <Input
                label={t.new_password || 'كلمة المرور الجديدة'}
                type="password"
                dir="ltr"
                variant="micro"
                {...register('newPassword')}
                error={errors.newPassword?.message}
              />
              <Input
                label={t.confirm_new_password || 'تأكيد الكلمة الجديدة'}
                type="password"
                dir="ltr"
                variant="micro"
                {...register('confirmPassword')}
                error={errors.confirmPassword?.message}
              />
            </div>

            {newPasswordValue !== '' && (
              <div className="flex items-center justify-between rounded-xl border border-slate-100 bg-slate-50 px-3 py-2 text-[11px] dark:border-slate-800 dark:bg-slate-900">
                <span className={`font-extrabold ${strength.color.split(' ')[1]}`}>
                  {t.password_strength_label || 'قوة الكلمة'}: {strength.label}
                </span>
                <div className="flex items-center gap-1">
                  {[1, 2, 3].map(level => (
                    <div
                      key={level}
                      className={`h-1.5 w-7 rounded-full ${
                        strength.score >= level
                          ? strength.color.split(' ')[0]
                          : 'bg-slate-200 dark:bg-slate-700'
                      }`}
                    />
                  ))}
                </div>
              </div>
            )}

            {changeError != null && (
              <p className="text-[11px] font-bold text-rose-600" role="alert">
                {changeError}
              </p>
            )}
          </div>

          <div className="flex justify-end border-t border-slate-100 pt-3 dark:border-slate-800">
            <Button
              type="submit"
              isLoading={isLoading}
              className="rounded-xl px-6 py-2 text-xs font-extrabold"
            >
              {t.update_password || 'تحديث كلمة المرور'}
            </Button>
          </div>
        </form>

        {/* Side Column: 2FA + Active Sessions */}
        <div className="flex flex-col gap-4 lg:col-span-5">
          {/* Two Factor Card */}
          <div className="rounded-2xl border border-slate-200 bg-[var(--app-surface)] p-4 shadow-xs dark:border-slate-800">
            <div className="mb-2 flex items-center justify-between">
              <div className="flex items-center gap-2">
                <div className="rounded-lg bg-emerald-50 p-1.5 text-emerald-600 dark:bg-emerald-950/40 dark:text-emerald-400">
                  <Smartphone size={16} />
                </div>
                <h3 className="text-xs font-extrabold text-slate-900 dark:text-slate-100">
                  {t.two_factor_auth || 'التحقق بخطوتين (2FA)'}
                </h3>
              </div>
              <span className="rounded-md bg-emerald-50 px-2 py-0.5 text-[10px] font-bold text-emerald-700 dark:bg-emerald-950/40 dark:text-emerald-300">
                Supabase Auth
              </span>
            </div>
            <p className="mb-3 text-[11px] font-bold leading-relaxed text-slate-500 dark:text-slate-400">
              {t.two_factor_auth_desc ||
                'طبقة حماية إضافية لحسابك مرتبطة بالبريد الإلكتروني وبمصادقة النظام الموحدة.'}
            </p>
            <div className="flex justify-end">
              <button
                type="button"
                onClick={() => {
                  showToast('إعدادات التحقق المزدوج متاحة ومُدارة عبر حساب الدخول الموحد', 'info');
                }}
                className="rounded-xl border border-blue-200 bg-blue-50 px-3 py-1.5 text-[11px] font-extrabold text-blue-700 transition-colors hover:bg-blue-100 dark:border-blue-900/50 dark:bg-blue-950/40 dark:text-blue-300"
              >
                {t.enable_protection || 'عرض حالة الحماية'}
              </button>
            </div>
          </div>

          {/* Terminate Active Sessions Danger Card */}
          <div className="rounded-2xl border border-rose-200 bg-rose-50/70 p-4 dark:border-rose-900/40 dark:bg-rose-950/20">
            <div className="mb-2 flex items-center gap-2">
              <div className="rounded-lg bg-rose-100 p-1.5 text-rose-600 dark:bg-rose-950/60 dark:text-rose-400">
                <LogOut size={15} />
              </div>
              <h3 className="text-xs font-extrabold text-rose-900 dark:text-rose-300">
                {t.terminate_sessions || 'إنهاء الجلسات النشطة'}
              </h3>
            </div>
            <p className="mb-3 text-[11px] font-bold leading-relaxed text-rose-700/80 dark:text-rose-300/80">
              {t.terminate_sessions_desc ||
                'تسجيل الخروج من كافة الأجهزة والمتصفحات الأخرى والإبقاء على جلستك الحالية فقط.'}
            </p>
            <button
              type="button"
              disabled={isTerminatingSessions}
              onClick={() => {
                setIsConfirmOpen(true);
              }}
              className="flex w-full items-center justify-center gap-2 rounded-xl bg-rose-600 py-2 text-xs font-extrabold text-white shadow-xs transition-all hover:bg-rose-700 active:scale-[0.99] disabled:opacity-60"
            >
              {isTerminatingSessions ? (
                <>
                  <Loader2 size={14} className="animate-spin" />
                  <span>{t.terminating_sessions || 'جاري إنهاء الجلسات...'}</span>
                </>
              ) : (
                <>
                  <LogOut size={14} />
                  <span>{t.logout_all_devices || 'تسجيل الخروج من كل الأجهزة الأخرى'}</span>
                </>
              )}
            </button>
            {terminateError != null && (
              <p className="mt-2 text-[11px] font-bold text-rose-600" role="alert">
                {terminateError}
              </p>
            )}
          </div>
        </div>
      </div>

      <ConfirmModal
        isOpen={isConfirmOpen}
        onClose={() => {
          if (!isTerminatingSessions) setIsConfirmOpen(false);
        }}
        onConfirm={() => {
          void handleConfirmTerminate();
        }}
        title={t.terminate_sessions_confirm_title || 'إنهاء الجلسات الأخرى؟'}
        message={
          t.terminate_sessions_confirm_desc ||
          'سيتم تسجيل الخروج من كافة الأجهزة والمتصفحات الأخرى المسجلة، وستبقى جلستك الحالية نشطة.'
        }
        confirmLabel={t.confirm_terminate_sessions || 'نعم، أنهِ الجلسات'}
        cancelLabel={t.cancel || 'إلغاء'}
        variant="danger"
        isLoading={isTerminatingSessions}
      />
    </section>
  );
};

export default SecuritySettings;
