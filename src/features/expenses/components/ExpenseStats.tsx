import React from 'react';
import { Receipt, CreditCard, Clock, Layers, Wallet } from 'lucide-react';
import StatCard from '../../../ui/common/StatCard';
import type { ExpenseStats as StatsType } from '../types';
import { formatCurrency, formatNumberDisplay } from '../../../core/utils';

interface Props {
  customStats?: StatsType;
}

const ExpenseStats: React.FC<Props> = ({ customStats }) => {
  if (!customStats) return null;

  const hasOwnerDrawings = (customStats.ownerDrawings ?? 0) > 0;

  return (
    <div
      data-stat-cards=""
      className={`grid gap-1 sm:gap-3 lg:gap-4 ${hasOwnerDrawings ? 'grid-cols-2 sm:grid-cols-5' : 'grid-cols-4'}`}
    >
      <StatCard
        title="إجمالي المصروفات التشغيلية"
        value={formatCurrency(customStats.totalExpenses)}
        {...(customStats.totalExpensesYER && customStats.totalExpensesYER > 0
          ? { subtext: `منها باليمني: ${customStats.totalExpensesYER.toLocaleString('en-US')} ر.ي` }
          : {})}
        icon={Receipt}
        colorClass="text-rose-600 dark:text-rose-400"
        iconBgClass="bg-rose-500"
      />
      <StatCard
        title="مصروفات معتمدة"
        value={formatCurrency(customStats.paidExpenses)}
        subtext="مرحّلة / مسددة"
        icon={CreditCard}
        colorClass="text-emerald-600 dark:text-emerald-400"
        iconBgClass="bg-emerald-500"
      />
      {hasOwnerDrawings ? (
        <StatCard
          title="مسحوبات المالك"
          value={formatCurrency(customStats.ownerDrawings ?? 0)}
          subtext="حقوق ملكية (خارج الأرباح)"
          icon={Wallet}
          colorClass="text-teal-600 dark:text-teal-400"
          iconBgClass="bg-teal-500"
        />
      ) : null}
      <StatCard
        title="مسودات بانتظار الاعتماد"
        value={formatCurrency(customStats.pendingExpenses)}
        subtext="غير مرحّلة بعد"
        icon={Clock}
        colorClass="text-amber-600 dark:text-amber-400"
        iconBgClass="bg-amber-500"
      />
      <StatCard
        title="الفئات النشطة"
        value={formatNumberDisplay(customStats.categoriesCount)}
        subtext="تنوع المصروفات"
        icon={Layers}
        colorClass="text-blue-600 dark:text-blue-400"
        iconBgClass="bg-blue-500"
      />
    </div>
  );
};

export default ExpenseStats;
