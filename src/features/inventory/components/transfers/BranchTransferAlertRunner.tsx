/* eslint-disable max-lines-per-function, complexity, @typescript-eslint/strict-boolean-expressions */
import React, { useState, useEffect, useRef, useCallback, lazy, Suspense } from 'react';
import { useAuthStore } from '@/features/auth/store';
import { usePermission } from '@/core/hooks/usePermission';
import { useBranchFilter } from '@/features/branches/hooks/useBranchFilter';
import { useStockTransferRequests, type StockTransferRequest } from '../../hooks/useStockTransferRequests';
import { useBranchTransferSubscription } from '../../hooks/useBranchTransferSubscription';
import { useSoundStore } from '@/features/notifications/store';
import { useConnectionStore } from '@/core/store/connectionStore';

const IncomingTransferApprovalModal = lazy(() =>
  import('./IncomingTransferApprovalModal').then(m => ({ default: m.IncomingTransferApprovalModal }))
);
const TransferDispatchedNotificationModal = lazy(() =>
  import('./TransferDispatchedNotificationModal').then(m => ({
    default: m.TransferDispatchedNotificationModal,
  }))
);

const BranchTransferAlertActive: React.FC<{ branchId: string }> = ({ branchId }) => {
  const { user } = useAuthStore();
  const companyId = user?.company_id;

  const [activeIncomingRequests, setActiveIncomingRequests] = useState<StockTransferRequest[] | null>(null);
  const [activeDispatchedRequests, setActiveDispatchedRequests] = useState<StockTransferRequest[] | null>(null);

  // تتبع المعرفات التي تم تنبيه المستخدم بها لمنع التكرار المزعج في نفس الجلسة
  const notifiedIncomingIdsRef = useRef<Set<string>>(new Set());
  const notifiedDispatchedIdsRef = useRef<Set<string>>(new Set());

  // جلب الطلبات الواردة المعلقة لفرع المستخدم الحالي
  const { data: requests, refetch } = useStockTransferRequests('all', branchId);

  const handleRealtimeUpdate = useCallback(() => {
    void refetch();
  }, [refetch]);

  // الاشتراك اللحظي في Supabase Realtime عبر هوك الطبقة الخدمية
  useBranchTransferSubscription(companyId, branchId, handleRealtimeUpdate);

  // 1. التحقق من الطلبات الواردة المعلقة وتنبيه الفرع المصدر فوراً بحزمة الأصناف
  useEffect(() => {
    if (!branchId || !requests || requests.length === 0) return;

    // البحث عن أحدث طلب وارد معلق موجه لهذا الفرع ولم يسبق إظهار نافذته
    const pendingIncoming = requests.find(
      r => r.source_branch_id === branchId && r.status === 'pending' && !notifiedIncomingIdsRef.current.has(r.id)
    );

    if (pendingIncoming && !activeIncomingRequests) {
      let group: StockTransferRequest[] = [];
      if (pendingIncoming.batch_id) {
        group = requests.filter(
          r => r.batch_id === pendingIncoming.batch_id && r.status === 'pending'
        );
      } else {
        const reqTime = new Date(pendingIncoming.created_at).getTime();
        group = requests.filter(
          r =>
            r.requester_branch_id === pendingIncoming.requester_branch_id &&
            r.source_branch_id === branchId &&
            r.status === 'pending' &&
            Math.abs(new Date(r.created_at).getTime() - reqTime) < 60000
        );
      }

      if (group.length === 0) group = [pendingIncoming];

      for (const item of group) {
        notifiedIncomingIdsRef.current.add(item.id);
      }
      setActiveIncomingRequests(group);
      void useSoundStore.getState().playNotificationSound('urgent', true);
    }

    // البحث عن أحدث طلب مكتمل أو معالج للفرع الطالب لإشعاره
    const justResolved = requests.find(
      r =>
        r.requester_branch_id === branchId &&
        (r.status === 'completed' || r.status === 'rejected') &&
        !notifiedDispatchedIdsRef.current.has(r.id)
    );

    if (justResolved && !activeDispatchedRequests) {
      const updatedAt = new Date(justResolved.updated_at).getTime();
      const tenMinutesAgo = Date.now() - 10 * 60 * 1000;
      if (updatedAt > tenMinutesAgo) {
        let group: StockTransferRequest[] = [];
        if (justResolved.batch_id) {
          group = requests.filter(
            r => r.batch_id === justResolved.batch_id && (r.status === 'completed' || r.status === 'rejected')
          );
        } else {
          group = [justResolved];
        }

        if (group.length === 0) group = [justResolved];

        for (const item of group) {
          notifiedDispatchedIdsRef.current.add(item.id);
        }
        setActiveDispatchedRequests(group);
        void useSoundStore.getState().playNotificationSound('high', true);
      }
    }
  }, [requests, branchId, activeIncomingRequests, activeDispatchedRequests]);

  // 2. مؤقت فحص احتياطي كل 60 ثانية فقط عند انقطاع Realtime وظهور التبويب
  useEffect(() => {
    if (!companyId || !branchId) return;

    const timer = setInterval(() => {
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
      if (useConnectionStore.getState().realtimeStatus === 'connected') return;
      void refetch();
    }, 60000);

    return () => {
      clearInterval(timer);
    };
  }, [companyId, branchId, refetch]);

  const hasIncoming = Boolean(activeIncomingRequests && activeIncomingRequests.length > 0);
  const hasDispatched = Boolean(activeDispatchedRequests && activeDispatchedRequests.length > 0);

  return (
    <>
      {/* النافذة المنبثقة للفرع المطلوب منه: مراجعة والموافقة وتحديد الكميات لكافة الأصناف */}
      {hasIncoming && (
        <Suspense fallback={null}>
          <IncomingTransferApprovalModal
            requests={activeIncomingRequests}
            isOpen={hasIncoming}
            onClose={() => {
              setActiveIncomingRequests(null);
            }}
          />
        </Suspense>
      )}

      {/* النافذة المنبثقة للفرع الطالب: إشعار بأن الأصناف تم شحنها واعتمادها بنجاح */}
      {hasDispatched && (
        <Suspense fallback={null}>
          <TransferDispatchedNotificationModal
            requests={activeDispatchedRequests}
            isOpen={hasDispatched}
            onClose={() => {
              setActiveDispatchedRequests(null);
            }}
            onViewTransfers={() => {
              window.location.hash = '#/inventory';
            }}
          />
        </Suspense>
      )}
    </>
  );
};

export const BranchTransferAlertRunner: React.FC = () => {
  const { hasPermission, isLoading } = usePermission('inventory:read');
  const { branchId } = useBranchFilter();
  if (isLoading || !hasPermission || !branchId) return null;
  return <BranchTransferAlertActive branchId={branchId} />;
};

export default BranchTransferAlertRunner;
