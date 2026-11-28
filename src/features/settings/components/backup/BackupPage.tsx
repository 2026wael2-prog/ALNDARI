import type React from 'react';
import {
  Database,
  Download,
  Upload,
  ShieldCheck,
  AlertTriangle,
  CloudSync,
  History,
  HardDrive,
  Zap,
  Info,
  Clock,
  Save,
  CheckCircle2,
  XCircle,
  CloudUpload,
  Server,
  ExternalLink,
  RefreshCw,
} from 'lucide-react';
import Button from '../../../../ui/base/Button';
import { cn } from '../../../../core/utils';
import { useBackupManager, type SystemBackupRunRow } from '../../hooks/useBackupManager';

const DESTINATION_LABELS: Record<SystemBackupRunRow['destination'], string> = {
  both: 'Drive + محلي',
  google_drive: 'Google Drive',
  local_disk: 'محلي فقط',
};

const BackupPage: React.FC = () => {
  const { state, actions, refs } = useBackupManager();
  const {
    isExporting,
    isExportingToDrive,
    isRunningEdgeBackup,
    isTestingEdge,
    autoConfig,
    isSavingConfig,
    stats,
    logs,
    serverBackupRuns,
    edgeNodes,
    edgeAvailable,
    edgeUrlDraft,
    edgeSecretDraft,
    edgeBranchCode,
    pendingOutboxCount,
    failedOutboxCount,
    lastMirrorSyncAt,
    migrationMissing,
  } = state;
  const {
    setAutoConfig,
    setEdgeUrlDraft,
    setEdgeSecretDraft,
    handleSaveAndTestEdgeUrl,
    handleEdgeCompressedBackup,
    handleExport,
    handleDriveExport,
    handleImportClick,
    handleFileChange,
    saveConfig,
  } = actions;
  const { fileInputRef } = refs;

  const getLocalIcon = (iconName: string) => {
    if (iconName === 'HardDrive') return HardDrive;
    if (iconName === 'CloudSync') return CloudSync;
    return ShieldCheck;
  };

  return (
    <section className="animate-in fade-in space-y-5 duration-300" dir="rtl">
      <input
        type="file"
        ref={fileInputRef}
        onChange={e => {
          void handleFileChange(e);
        }}
        accept=".json,.gz,application/json,application/gzip"
        className="hidden"
      />

      {/* Unified Section Header */}
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-slate-200 pb-3 dark:border-slate-800">
        <div className="flex items-center gap-3">
          <div className="rounded-xl bg-slate-900 p-2 text-white shadow-xs dark:bg-blue-600">
            <Database size={20} />
          </div>
          <div>
            <h2 className="text-sm font-extrabold text-slate-900 dark:text-white md:text-base">
              النسخ الاحتياطي السحابي وخادم الفرع المحلي
            </h2>
            <p className="mt-0.5 text-[11px] font-bold text-slate-500 dark:text-slate-400">
              المرآة المحلية، طابور المزامنة الأوفلاين، والرفع المضغوط إلى Google Drive
            </p>
          </div>
        </div>

        <span
          className={cn(
            'inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1 text-[11px] font-extrabold',
            edgeAvailable
              ? 'border-emerald-200 bg-emerald-50 text-emerald-700 dark:border-emerald-900/40 dark:bg-emerald-950/30 dark:text-emerald-300'
              : 'border-amber-200 bg-amber-50 text-amber-800 dark:border-amber-900/40 dark:bg-amber-950/30 dark:text-amber-300'
          )}
        >
          <span
            className={cn(
              'h-2 w-2 rounded-full',
              edgeAvailable ? 'animate-pulse bg-emerald-500' : 'bg-amber-500'
            )}
          />
          {edgeAvailable
            ? `خادم فرع ${edgeBranchCode ?? 'B1'} متصل وجاهز`
            : 'الخادم المحلي غير متصل على هذا الجهاز'}
        </span>
      </div>

      {migrationMissing && (
        <div className="flex items-start gap-3 rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-xs font-bold text-amber-950 dark:border-amber-800 dark:bg-amber-950/40 dark:text-amber-200">
          <AlertTriangle size={16} className="mt-0.5 shrink-0 text-amber-600" />
          <div>
            <p className="font-extrabold">
              بانتظار تطبيق هجرة Wave 48 على Supabase لعرض سجل النسخ الاحتياطية ونبض الخادم من السحابة.
            </p>
            <p className="mt-0.5 font-mono text-[11px] opacity-80" dir="ltr">
              supabase/migrations/20261128010000_wave48_offline_outbox_and_backup_hub.sql
            </p>
          </div>
        </div>
      )}

      {/* Tier 1: Compact 4-Metric KPI Strip */}
      <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">
        <div className="rounded-xl border border-slate-200 bg-[var(--app-surface)] p-3.5 shadow-xs dark:border-slate-800">
          <span className="block text-[11px] font-bold text-slate-500 dark:text-slate-400">
            حالة خادم الفرع ({edgeBranchCode ?? 'B1'})
          </span>
          <span
            className={cn(
              'mt-1.5 flex items-center gap-1.5 text-xs font-extrabold',
              edgeAvailable ? 'text-emerald-600 dark:text-emerald-400' : 'text-amber-600 dark:text-amber-400'
            )}
          >
            {edgeAvailable ? <CheckCircle2 size={14} /> : <AlertTriangle size={14} />}
            {edgeAvailable ? 'متصل وفعّال' : 'غير متصل'}
          </span>
          <span className="mt-1 block truncate font-mono text-[10px] text-slate-400" dir="ltr">
            {lastMirrorSyncAt ? new Date(lastMirrorSyncAt).toLocaleString('en-GB') : 'بانتظار المزامنة'}
          </span>
        </div>

        <div className="rounded-xl border border-slate-200 bg-[var(--app-surface)] p-3.5 shadow-xs dark:border-slate-800">
          <span className="block text-[11px] font-bold text-slate-500 dark:text-slate-400">
            طابور الأوفلاين
          </span>
          <div className="mt-1.5 flex items-baseline gap-2" dir="ltr">
            <span className="font-mono text-lg font-extrabold text-slate-900 dark:text-white">
              {pendingOutboxCount}
            </span>
            <span className="text-[11px] font-bold text-slate-500">معلق</span>
            {failedOutboxCount > 0 && (
              <span className="rounded bg-rose-100 px-1.5 py-0.5 font-mono text-[10px] font-extrabold text-rose-700 dark:bg-rose-950/60 dark:text-rose-300">
                {failedOutboxCount} فشل
              </span>
            )}
          </div>
          <span className="mt-1 block text-[10px] font-bold text-slate-400">
            يُرحَّل تلقائياً عند توفر الشبكة
          </span>
        </div>

        <div className="rounded-xl border border-slate-200 bg-[var(--app-surface)] p-3.5 shadow-xs dark:border-slate-800">
          <span className="block text-[11px] font-bold text-slate-500 dark:text-slate-400">
            النسخ السحابية المسجلة
          </span>
          <span
            dir="ltr"
            className="mt-1.5 block font-mono text-lg font-extrabold text-blue-600 dark:text-blue-400"
          >
            {serverBackupRuns.length}
          </span>
          <span className="mt-1 block text-[10px] font-bold text-slate-400">
            GZip + SHA-256 + Drive
          </span>
        </div>

        <div className="rounded-xl border border-slate-200 bg-[var(--app-surface)] p-3.5 shadow-xs dark:border-slate-800">
          <span className="block text-[11px] font-bold text-slate-500 dark:text-slate-400">
            ذاكرة المتصفح المؤقتة
          </span>
          <span
            dir="ltr"
            className="mt-1.5 block font-mono text-lg font-extrabold text-slate-900 dark:text-white"
          >
            {stats.spaceUsed}
          </span>
          <span className="mt-1 block text-[10px] font-bold text-slate-400">
            سعة التخزين المحلية الآمنة
          </span>
        </div>
      </div>

      {/* Tier 2: Two-Column Control Grid */}
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-12">
        {/* Right Column (7 cols): Local Branch Edge Gateway + Drive Backup Trigger */}
        <div className="flex flex-col justify-between space-y-4 rounded-2xl border border-slate-200 bg-[var(--app-surface)] p-5 shadow-xs dark:border-slate-800 lg:col-span-7">
          <div className="space-y-4">
            <div className="flex items-center justify-between border-b border-slate-100 pb-2.5 dark:border-slate-800">
              <div className="flex items-center gap-2">
                <span className="h-4 w-1 rounded-full bg-blue-600" />
                <h3 className="text-xs font-extrabold text-slate-900 dark:text-white">
                  خادم الفرع المحلي والرفع المضغوط إلى Google Drive
                </h3>
              </div>
              <Server size={15} className="text-blue-600" />
            </div>

            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <div>
                <label
                  htmlFor="edge-server-url-input"
                  className="mb-1 block text-[11px] font-bold text-slate-600 dark:text-slate-400"
                >
                  عنوان الخادم المحلي (نفس الجهاز أو IP المحل)
                </label>
                <input
                  id="edge-server-url-input"
                  type="text"
                  dir="ltr"
                  value={edgeUrlDraft}
                  onChange={e => {
                    setEdgeUrlDraft(e.target.value);
                  }}
                  placeholder="http://127.0.0.1:8787"
                  className="h-9 w-full rounded-xl border border-slate-200 bg-slate-50 px-3 font-mono text-xs font-bold text-slate-900 outline-none focus:border-blue-500 dark:border-slate-700 dark:bg-slate-900 dark:text-white"
                />
              </div>

              <div>
                <label
                  htmlFor="edge-server-secret-input"
                  className="mb-1 block text-[11px] font-bold text-slate-600 dark:text-slate-400"
                >
                  رمز الحماية المشترك (EDGE_SHARED_SECRET)
                </label>
                <input
                  id="edge-server-secret-input"
                  type="password"
                  dir="ltr"
                  value={edgeSecretDraft}
                  onChange={e => {
                    setEdgeSecretDraft(e.target.value);
                  }}
                  placeholder="اختياري إذا كان مفعلاً في .env.edge"
                  className="h-9 w-full rounded-xl border border-slate-200 bg-slate-50 px-3 font-mono text-xs font-bold text-slate-900 outline-none focus:border-blue-500 dark:border-slate-700 dark:bg-slate-900 dark:text-white"
                />
              </div>
            </div>

            {edgeNodes.length > 0 && (
              <div className="space-y-2 pt-1">
                <span className="block text-[11px] font-bold text-slate-500 dark:text-slate-400">
                  سيرفرات الفروع المتصلة بالسحابة
                </span>
                <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                  {edgeNodes.map(node => (
                    <div
                      key={node.id}
                      className="rounded-xl border border-slate-200 bg-slate-50 p-2.5 text-[11px] dark:border-slate-800 dark:bg-slate-900/60"
                    >
                      <div className="flex items-center justify-between font-extrabold">
                        <span className="text-slate-900 dark:text-white">
                          فرع {node.branch_code} {node.hostname ? `(${node.hostname})` : ''}
                        </span>
                        <span className="rounded bg-emerald-100 px-1.5 py-0.5 text-[10px] text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300">
                          {node.status}
                        </span>
                      </div>
                      <div className="mt-1.5 flex flex-wrap gap-x-3 gap-y-1 font-bold text-slate-500 dark:text-slate-400">
                        <span>الأصناف: {(node.mirror_products_count ?? 0).toLocaleString('en-US')}</span>
                        <span>الأطراف: {(node.mirror_parties_count ?? 0).toLocaleString('en-US')}</span>
                        <span>الذاكرة: {node.memory_rss_mb ?? '--'} MB</span>
                      </div>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </div>

          <div className="flex flex-wrap items-center gap-2 border-t border-slate-100 pt-3 dark:border-slate-800">
            <button
              type="button"
              disabled={isTestingEdge}
              onClick={() => {
                void handleSaveAndTestEdgeUrl();
              }}
              className="flex h-9 items-center gap-1.5 rounded-xl border border-slate-300 bg-white px-4 text-xs font-extrabold text-slate-800 transition-colors hover:bg-slate-50 disabled:opacity-50 dark:border-slate-700 dark:bg-slate-900 dark:text-white dark:hover:bg-slate-800"
            >
              <RefreshCw size={13} className={isTestingEdge ? 'animate-spin' : ''} />
              <span>حفظ وفحص الاتصال</span>
            </button>

            <button
              type="button"
              disabled={!edgeAvailable || isRunningEdgeBackup}
              onClick={() => {
                void handleEdgeCompressedBackup();
              }}
              className="flex h-9 flex-1 items-center justify-center gap-2 rounded-xl bg-blue-600 px-4 text-xs font-extrabold text-white shadow-xs transition-all hover:bg-blue-700 active:scale-[0.99] disabled:opacity-50"
            >
              <CloudUpload size={15} className={isRunningEdgeBackup ? 'animate-bounce' : ''} />
              <span>
                {isRunningEdgeBackup
                  ? 'جاري ضغط ورفع النسخة...'
                  : 'نسخة مضغوطة فورية (خادم الفرع ← Google Drive)'}
              </span>
            </button>
          </div>
        </div>

        {/* Left Column (5 cols): Automation Scheduler + Manual Export/Restore */}
        <div className="flex flex-col justify-between space-y-4 rounded-2xl border border-slate-200 bg-[var(--app-surface)] p-5 shadow-xs dark:border-slate-800 lg:col-span-5">
          <div className="space-y-4">
            <div className="flex items-center justify-between border-b border-slate-100 pb-2.5 dark:border-slate-800">
              <div className="flex items-center gap-2">
                <span className="h-4 w-1 rounded-full bg-emerald-500" />
                <h3 className="text-xs font-extrabold text-slate-900 dark:text-white">
                  الجدولة الآلية والأدوات اليدوية
                </h3>
              </div>
              <Zap size={15} className={autoConfig.enabled ? 'text-emerald-500' : 'text-slate-400'} />
            </div>

            {/* Toggle Row */}
            <div className="flex items-center justify-between rounded-xl border border-slate-100 bg-slate-50 px-3 py-2.5 dark:border-slate-800 dark:bg-slate-900/60">
              <div>
                <p className="text-xs font-extrabold text-slate-900 dark:text-white">
                  النسخ التلقائي{' '}
                  {autoConfig.frequency === 'daily'
                    ? 'اليومي'
                    : autoConfig.frequency === 'weekly'
                      ? 'الأسبوعي'
                      : 'الشهري'}{' '}
                  (23:30)
                </p>
                <p className="text-[10px] font-bold text-slate-500">
                  يرفع إلى Google Drive ويحتفظ بالقرص المحلي
                </p>
              </div>
              <label className="relative inline-flex cursor-pointer items-center">
                <input
                  type="checkbox"
                  aria-label="تفعيل الجدولة الآلية"
                  checked={autoConfig.enabled}
                  onChange={e => {
                    setAutoConfig({ ...autoConfig, enabled: e.target.checked });
                  }}
                  className="peer sr-only"
                />
                <div className="peer h-6 w-11 rounded-full bg-slate-300 after:absolute after:start-[2px] after:top-[2px] after:h-5 after:w-5 after:rounded-full after:bg-white after:transition-all after:content-[''] peer-checked:bg-blue-600 peer-checked:after:translate-x-full dark:bg-slate-700 rtl:peer-checked:after:-translate-x-full" />
              </label>
            </div>

            {/* Frequency + Retention */}
            <div
              className={cn(
                'space-y-3 transition-opacity',
                !autoConfig.enabled && 'pointer-events-none opacity-40'
              )}
            >
              <div>
                <span className="mb-1.5 flex items-center gap-1.5 text-[11px] font-bold text-slate-600 dark:text-slate-400">
                  <Clock size={12} className="text-blue-600" /> دورية النسخ
                </span>
                <div className="grid grid-cols-3 gap-1 rounded-xl border border-slate-200 bg-slate-50 p-1 dark:border-slate-800 dark:bg-slate-900">
                  {(['daily', 'weekly', 'monthly'] as const).map(freq => (
                    <button
                      type="button"
                      key={freq}
                      onClick={() => {
                        setAutoConfig({ ...autoConfig, frequency: freq });
                      }}
                      className={cn(
                        'rounded-lg py-1.5 text-[11px] font-extrabold transition-all',
                        autoConfig.frequency === freq
                          ? 'bg-white text-blue-600 shadow-xs dark:bg-slate-800 dark:text-blue-400'
                          : 'text-slate-500 hover:text-slate-800 dark:hover:text-slate-200'
                      )}
                    >
                      {freq === 'daily' ? 'يومي' : freq === 'weekly' ? 'أسبوعي' : 'شهري'}
                    </button>
                  ))}
                </div>
              </div>

              <div>
                <div className="mb-1 flex items-center justify-between text-[11px] font-bold text-slate-600 dark:text-slate-400">
                  <span className="flex items-center gap-1.5">
                    <History size={12} className="text-emerald-600" /> مدة الاحتفاظ بالنسخ
                  </span>
                  <span className="font-mono font-extrabold text-blue-600 dark:text-blue-400">
                    {autoConfig.retentionDays} يوم
                  </span>
                </div>
                <input
                  type="range"
                  aria-label="فترة الاستبقاء بالأيام"
                  min="7"
                  max="365"
                  step="7"
                  value={autoConfig.retentionDays}
                  onChange={e => {
                    setAutoConfig({ ...autoConfig, retentionDays: parseInt(e.target.value, 10) });
                  }}
                  className="h-1.5 w-full cursor-pointer appearance-none rounded-lg bg-slate-200 accent-blue-600 dark:bg-slate-700"
                />
              </div>
            </div>

            <div className="flex justify-end">
              <Button
                onClick={() => {
                  void saveConfig();
                }}
                isLoading={isSavingConfig}
                className="rounded-xl px-5 py-1.5 text-xs font-extrabold"
                leftIcon={<Save size={14} />}
              >
                حفظ الجدولة
              </Button>
            </div>
          </div>

          {/* Manual Archive Actions */}
          <div className="space-y-2.5 border-t border-slate-100 pt-3 dark:border-slate-800">
            <span className="block text-[11px] font-bold text-slate-500 dark:text-slate-400">
              أدوات يدوية سريعة (JSON / .json.gz)
            </span>
            <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
              <button
                type="button"
                onClick={() => {
                  void handleExport();
                }}
                disabled={isExporting || isExportingToDrive}
                className="flex items-center justify-center gap-1.5 rounded-xl border border-emerald-200 bg-emerald-50 px-2.5 py-2 text-[11px] font-extrabold text-emerald-800 transition-colors hover:bg-emerald-100 disabled:opacity-50 dark:border-emerald-900/50 dark:bg-emerald-950/30 dark:text-emerald-300"
              >
                <Download size={13} />
                <span>تنزيل نسخة</span>
              </button>

              <button
                type="button"
                onClick={() => {
                  void handleDriveExport();
                }}
                disabled={isExporting || isExportingToDrive}
                className="flex items-center justify-center gap-1.5 rounded-xl border border-blue-200 bg-blue-50 px-2.5 py-2 text-[11px] font-extrabold text-blue-800 transition-colors hover:bg-blue-100 disabled:opacity-50 dark:border-blue-900/50 dark:bg-blue-950/30 dark:text-blue-300"
              >
                <CloudUpload size={13} />
                <span>رفع المتصفح</span>
              </button>

              <button
                type="button"
                onClick={handleImportClick}
                className="flex items-center justify-center gap-1.5 rounded-xl border border-rose-200 bg-rose-50 px-2.5 py-2 text-[11px] font-extrabold text-rose-800 transition-colors hover:bg-rose-100 dark:border-rose-900/50 dark:bg-rose-950/30 dark:text-rose-300"
              >
                <Upload size={13} />
                <span>استعادة ملف</span>
              </button>
            </div>
            <p className="flex items-center gap-1.5 text-[10px] font-bold text-rose-700 dark:text-rose-400">
              <AlertTriangle size={12} className="shrink-0" />
              الاستعادة تحل محل السجلات المطابقة — خاص بالمالك بعد التأكد من آخر نسخة.
            </p>
          </div>
        </div>
      </div>

      {/* Tier 3: Structured Backup History Table */}
      <div className="overflow-hidden rounded-2xl border border-slate-200 bg-[var(--app-surface)] shadow-xs dark:border-slate-800">
        <div className="flex items-center justify-between border-b border-slate-200 bg-slate-50 px-5 py-3 dark:border-slate-800 dark:bg-slate-900/60">
          <div className="flex items-center gap-2">
            <CloudUpload size={16} className="text-blue-600" />
            <h3 className="text-xs font-extrabold text-slate-900 dark:text-white">
              سجل النسخ الاحتياطية المضغوطة (Google Drive والقرص المحلي)
            </h3>
          </div>
          <span className="font-mono text-[11px] font-bold text-slate-500">
            آخر {serverBackupRuns.length || logs.length} عمليات
          </span>
        </div>

        {serverBackupRuns.length > 0 ? (
          <div className="overflow-x-auto overscroll-x-contain overscroll-y-auto touch-pan-x touch-pan-y touch-pinch-zoom">
            <table className="w-full text-right text-xs">
              <thead className="border-b border-slate-200 bg-slate-50/70 text-[11px] font-extrabold text-slate-600 dark:border-slate-800 dark:bg-slate-900/40 dark:text-slate-300">
                <tr>
                  <th className="px-4 py-2.5">اسم الأرشيف</th>
                  <th className="px-4 py-2.5">الوجهة</th>
                  <th className="px-4 py-2.5">الحجم والصفوف</th>
                  <th className="px-4 py-2.5">التاريخ والوقت</th>
                  <th className="px-4 py-2.5">الحالة</th>
                  <th className="px-4 py-2.5 text-center">إجراء</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-100 dark:divide-slate-800">
                {serverBackupRuns.map(run => (
                  <tr
                    key={run.id}
                    className="transition-colors hover:bg-slate-50/80 dark:hover:bg-slate-900/40"
                  >
                    <td className="px-4 py-3">
                      <span className="block font-mono font-extrabold text-slate-900 dark:text-white" dir="ltr">
                        {run.file_name || 'Backup Archive'}
                      </span>
                      {run.sha256 && (
                        <span className="font-mono text-[10px] text-slate-400" dir="ltr">
                          SHA256: {run.sha256.slice(0, 12)}…
                        </span>
                      )}
                      {run.error_message && (
                        <p className="mt-1 max-w-md text-[11px] font-bold text-rose-600">
                          {run.error_message}
                        </p>
                      )}
                    </td>
                    <td className="whitespace-nowrap px-4 py-3">
                      <span className="inline-block rounded-md bg-blue-50 px-2 py-0.5 text-[10px] font-extrabold text-blue-700 dark:bg-blue-950/60 dark:text-blue-300">
                        {DESTINATION_LABELS[run.destination] ?? run.destination}
                      </span>
                    </td>
                    <td className="whitespace-nowrap px-4 py-3 font-mono text-[11px] font-bold text-slate-700 dark:text-slate-300" dir="ltr">
                      {((run.compressed_bytes ?? 0) / 1024 / 1024).toFixed(2)} MB ·{' '}
                      {(run.total_rows ?? 0).toLocaleString('en-US')} rows
                    </td>
                    <td className="whitespace-nowrap px-4 py-3 font-mono text-[11px] font-bold text-slate-500" dir="ltr">
                      {run.started_at ? new Date(run.started_at).toLocaleString('en-GB') : '--'}
                    </td>
                    <td className="px-4 py-3">
                      <span
                        className={cn(
                          'inline-flex items-center gap-1 rounded-full border px-2.5 py-0.5 text-[10px] font-extrabold',
                          run.status === 'success'
                            ? 'border-emerald-200 bg-emerald-50 text-emerald-700 dark:border-emerald-900/50 dark:bg-emerald-950/40 dark:text-emerald-300'
                            : run.status === 'running'
                              ? 'border-blue-200 bg-blue-50 text-blue-700 dark:border-blue-900/50 dark:bg-blue-950/40 dark:text-blue-300'
                              : 'border-rose-200 bg-rose-50 text-rose-700 dark:border-rose-900/50 dark:bg-rose-950/40 dark:text-rose-300'
                        )}
                      >
                        {run.status === 'success' ? (
                          <CheckCircle2 size={11} />
                        ) : run.status === 'running' ? (
                          <RefreshCw size={11} className="animate-spin" />
                        ) : (
                          <XCircle size={11} />
                        )}
                        <span>
                          {run.status === 'success'
                            ? 'ناجحة'
                            : run.status === 'running'
                              ? 'جارية'
                              : 'فاشلة'}
                        </span>
                      </span>
                    </td>
                    <td className="px-4 py-3 text-center">
                      {run.drive_web_link ? (
                        <a
                          href={run.drive_web_link}
                          target="_blank"
                          rel="noopener noreferrer"
                          className="inline-flex items-center gap-1 rounded-lg border border-blue-200 bg-blue-50 px-2.5 py-1 text-[11px] font-extrabold text-blue-700 hover:bg-blue-100 dark:border-blue-800 dark:bg-blue-950 dark:text-blue-200"
                        >
                          <ExternalLink size={12} />
                          <span>فتح في Drive</span>
                        </a>
                      ) : (
                        <span className="text-[11px] font-bold text-slate-400">محلي</span>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        ) : logs.length > 0 ? (
          <div className="divide-y divide-slate-100 dark:divide-slate-800">
            {logs.map(
              (log: {
                id: string;
                icon: string;
                action: string;
                time: string;
                size: string;
                status: string;
              }) => {
                const Icon = getLocalIcon(log.icon);
                return (
                  <div
                    key={log.id}
                    className="flex items-center justify-between px-5 py-3 text-xs hover:bg-slate-50/70 dark:hover:bg-slate-900/40"
                  >
                    <div className="flex items-center gap-3">
                      <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-slate-100 text-slate-500 dark:bg-slate-800">
                        <Icon size={15} />
                      </div>
                      <div>
                        <p className="font-extrabold text-slate-800 dark:text-slate-100">{log.action}</p>
                        <p className="text-[10px] font-bold text-slate-400">{log.time}</p>
                      </div>
                    </div>
                    <div className="flex items-center gap-3">
                      <span dir="ltr" className="font-mono text-[11px] font-bold text-slate-500">
                        {log.size}
                      </span>
                      <span
                        className={cn(
                          'inline-flex items-center gap-1 rounded-full border px-2.5 py-0.5 text-[10px] font-extrabold',
                          log.status === 'Success'
                            ? 'border-emerald-200 bg-emerald-50 text-emerald-700 dark:border-emerald-900/50 dark:bg-emerald-950/40 dark:text-emerald-300'
                            : 'border-rose-200 bg-rose-50 text-rose-700 dark:border-rose-900/50 dark:bg-rose-950/40 dark:text-rose-300'
                        )}
                      >
                        {log.status === 'Success' ? <CheckCircle2 size={10} /> : <XCircle size={10} />}
                        {log.status === 'Success' ? 'ناجحة' : 'فاشلة'}
                      </span>
                    </div>
                  </div>
                );
              }
            )}
          </div>
        ) : (
          <div className="flex flex-col items-center justify-center py-10 text-center text-slate-400">
            <Info size={26} className="mb-2 opacity-60" />
            <p className="text-xs font-bold">لا توجد سجلات نسخ احتياطي مسجلة حالياً</p>
          </div>
        )}
      </div>
    </section>
  );
};

export default BackupPage;
