import React, { useEffect, useState } from 'react';
import {
  MessageSquare,
  X,
  Minus,
  Maximize2,
  ChevronLeft,
  Minimize2,
  ExternalLink,
} from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { ROUTES } from '../../../core/routes/paths';
import { useChatStore } from '../stores/chatStore';
import { useAuthStore } from '../../auth/store';
import { useChatRealtime } from '../hooks/useChatRealtime';
import { ConversationList } from './ConversationList';
import { ConversationView } from './ConversationView';

export const FloatingChatWidget: React.FC = () => {
  const navigate = useNavigate();
  const { user } = useAuthStore();
  const {
    isFloatingOpen,
    setFloatingOpen,
    isFloatingMinimized,
    toggleFloatingMinimized,
    activeChannelId,
    setActiveChannel,
    fetchChannels,
    getTotalUnreadCount,
  } = useChatStore();

  const [isExpanded, setIsExpanded] = useState(false);

  // Initialize Realtime subscription
  useChatRealtime();

  useEffect(() => {
    if (user?.company_id && user?.id) {
      fetchChannels(user.company_id, user.id);
    }
  }, [user?.company_id, user?.id, fetchChannels]);

  const totalUnread = getTotalUnreadCount();

  const handleOpenHub = () => {
    setFloatingOpen(false);
    navigate(ROUTES.DASHBOARD.CHAT);
  };

  // If chat is not opened, render floating launcher bubble
  if (!isFloatingOpen) {
    return (
      <div data-floating-chat-launcher="true" data-declutter="" className="fixed bottom-[calc(4.25rem_+_env(safe-area-inset-bottom))] end-3 z-40 md:bottom-5 md:end-5">
        <button
          onClick={() => {
            setFloatingOpen(true);
          }}
          className="relative flex h-11 w-11 items-center justify-center rounded-xl bg-[var(--accent)] text-white shadow-lg max-md:h-9 max-md:w-9 max-md:opacity-70 transition-all duration-200 hover:scale-105 hover:shadow-2xl active:scale-95 md:h-12 md:w-12 md:rounded-2xl"
          title="محادثات الفروع والموظفين"
        >
          <MessageSquare size={18} className="md:h-5 md:w-5" />
          {totalUnread > 0 && (
            <span className="absolute -end-1 -top-1 flex h-4 min-w-[16px] animate-pulse items-center justify-center rounded-full bg-rose-500 px-1 text-[10px] font-bold text-white shadow-md md:h-5 md:min-w-[20px]">
              {totalUnread > 99 ? '99+' : totalUnread}
            </span>
          )}
        </button>
      </div>
    );
  }

  // Minimized state
  if (isFloatingMinimized) {
    return (
      <div className="fixed bottom-[calc(4.5rem_+_env(safe-area-inset-bottom))] end-4 z-40 flex items-center gap-2 rounded-2xl border border-[var(--app-border)] bg-[var(--app-surface)] p-2 shadow-xl md:bottom-5 md:end-5">
        <button
          onClick={toggleFloatingMinimized}
          className="flex items-center gap-2 px-2 text-xs font-bold text-[var(--app-text)] hover:text-[var(--accent)]"
        >
          <MessageSquare size={18} className="text-[var(--accent)]" />
          <span>المحادثات</span>
          {totalUnread > 0 && (
            <span className="py-0.2 rounded-full bg-rose-500 px-1.5 text-[10px] font-bold text-white">
              {totalUnread}
            </span>
          )}
        </button>
        <button
          onClick={() => {
            setFloatingOpen(false);
          }}
          className="flex h-6 w-6 items-center justify-center rounded-lg text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]"
        >
          <X size={14} />
        </button>
      </div>
    );
  }

  // Expanded Floating Window
  return (
    /**
     * `max-h-[calc(100dvh-…)]` يحمي من تجاوز الشاشة: الارتفاع الثابت (480/520px)
     * مع الإزاحة السفلية 4.5rem كان يتجاوز الشاشات القصيرة (أو شاشة الهاتف عند
     * فتح لوحة المفاتيح) فيخرج أعلى النافذة أو صندوق الكتابة عن حدود العرض.
     */
    <div
      className={`fixed bottom-[calc(4.25rem_+_env(safe-area-inset-bottom))] end-2 z-40 flex max-h-[calc(100dvh-6.5rem)] min-h-0 flex-col overflow-hidden rounded-2xl border border-[var(--app-border)] bg-[var(--app-surface)] shadow-2xl transition-all duration-300 md:bottom-5 md:end-5 md:max-h-[calc(100dvh-3rem)] ${
        isExpanded
          ? 'h-[min(65dvh,460px)] w-[calc(100vw-1rem)] sm:w-[680px] md:h-[85dvh]'
          : 'h-[min(60dvh,400px)] w-[calc(100vw-1rem)] sm:w-[390px] md:h-[520px]'
      }`}
    >
      {/* Floating Header */}
      <div className="flex min-w-0 flex-shrink-0 items-center justify-between gap-2 border-b border-[var(--app-border)] bg-[var(--app-surface)] px-3 py-2">
        <div className="flex min-w-0 items-center gap-2">
          {activeChannelId && (
            <button
              onClick={() => {
                setActiveChannel(null);
              }}
              className="flex h-7 w-7 flex-shrink-0 items-center justify-center rounded-lg text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]"
              title="الرجوع للقائمة"
            >
              <ChevronLeft size={16} />
            </button>
          )}
          <span className="truncate text-xs font-bold text-[var(--app-text)]">
            محادثات وتواصل الفروع
          </span>
        </div>

        <div className="flex flex-shrink-0 items-center gap-1">
          <button
            onClick={handleOpenHub}
            title="فتح في صفحة كاملة"
            className="flex h-7 w-7 items-center justify-center rounded-lg text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]"
          >
            <ExternalLink size={14} />
          </button>
          <button
            onClick={() => {
              setIsExpanded(!isExpanded);
            }}
            title={isExpanded ? 'تصغير' : 'توسيع'}
            className="hidden h-7 w-7 items-center justify-center rounded-lg text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)] sm:flex"
          >
            {isExpanded ? <Minimize2 size={14} /> : <Maximize2 size={14} />}
          </button>
          <button
            onClick={toggleFloatingMinimized}
            title="إنزال"
            className="flex h-7 w-7 items-center justify-center rounded-lg text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)]"
          >
            <Minus size={14} />
          </button>
          <button
            onClick={() => {
              setFloatingOpen(false);
            }}
            title="إغلاق"
            className="flex h-7 w-7 items-center justify-center rounded-lg text-[var(--app-text-secondary)] hover:bg-[var(--app-surface-hover)] hover:text-rose-500"
          >
            <X size={14} />
          </button>
        </div>
      </div>

      {/* Floating Content Body */}
      <div className="flex min-h-0 flex-1 overflow-hidden">
        {/* If expanded on desktop, show two panes; otherwise show active view */}
        {isExpanded ? (
          <div className="flex h-full min-h-0 w-full">
            <div className="min-h-0 w-64 min-w-0 flex-shrink-0 border-e border-[var(--app-border)]">
              <ConversationList />
            </div>
            <div className="min-h-0 min-w-0 flex-1">
              <ConversationView />
            </div>
          </div>
        ) : activeChannelId ? (
          <ConversationView
            onBack={() => {
              setActiveChannel(null);
            }}
          />
        ) : (
          <ConversationList />
        )}
      </div>
    </div>
  );
};
