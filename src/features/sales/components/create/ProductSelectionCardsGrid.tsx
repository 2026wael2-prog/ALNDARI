import type { FC } from 'react';
import { Eye, GitBranch, Package, Plus, Sparkles } from 'lucide-react';
import type { Product } from '../../../inventory/types';
import { summarizeProductBranchAvailability } from '../../../inventory/utils/branchStockSummary';
import { cn, formatCurrency } from '../../../../core/utils';

interface ProductSelectionCardsGridProps {
  products: Product[];
  isLoading: boolean;
  effectiveBranchId: string | null;
  mode: 'sale' | 'purchase' | 'quotation';
  onSelect: (product: Product) => void;
  onViewProduct: (product: Product) => void;
  onRequestFromBranch: (product: Product) => void;
}

interface CardTheme {
  bar: string;
  border: string;
  badge: string;
  label: string;
}

const getCardTheme = (stock: number, hasOtherBranch: boolean): CardTheme => {
  if (stock > 5) {
    return {
      bar: 'from-emerald-500 via-teal-500 to-cyan-500',
      border: 'border-emerald-200/80 hover:border-emerald-400 dark:border-emerald-900/50',
      badge: 'bg-emerald-100 text-emerald-800 dark:bg-emerald-950/60 dark:text-emerald-300',
      label: String(stock),
    };
  }
  if (stock > 0) {
    return {
      bar: 'from-amber-500 via-orange-500 to-yellow-500',
      border: 'border-amber-200/80 hover:border-amber-400 dark:border-amber-900/50',
      badge: 'bg-amber-100 text-amber-800 dark:bg-amber-950/60 dark:text-amber-300',
      label: String(stock),
    };
  }
  if (hasOtherBranch) {
    return {
      bar: 'from-indigo-500 via-violet-500 to-purple-500',
      border: 'border-indigo-200/80 hover:border-indigo-400 dark:border-indigo-900/50',
      badge: 'bg-indigo-100 text-indigo-800 dark:bg-indigo-950/60 dark:text-indigo-300',
      label: 'فرع آخر',
    };
  }
  return {
    bar: 'from-rose-500 via-red-500 to-pink-500',
    border: 'border-rose-200/70 hover:border-rose-400 dark:border-rose-900/40',
    badge: 'bg-rose-100 text-rose-800 dark:bg-rose-950/60 dark:text-rose-300',
    label: 'نفذ',
  };
};

const resolvePrice = (product: Product, mode: 'sale' | 'purchase' | 'quotation'): number => {
  if (mode === 'purchase') {
    const cost = product.cost_price;
    if (cost > 0) return cost;
    return product.purchase_price ?? 0;
  }
  return product.selling_price ?? 0;
};

const ExplorerCardBody: FC<{
  product: Product;
  theme: CardTheme;
}> = ({ product, theme }) => {
  const partNumber = (product as { part_number?: string | null }).part_number ?? '';
  const brand = product.brand ?? '';
  const size = product.size ?? '';
  return (
    <div className="flex flex-1 flex-col gap-1.5 p-2 sm:p-3">
      <div className="flex items-start justify-between gap-1">
        <span className={cn('inline-flex items-center gap-0.5 rounded-md px-1.5 py-0.5 font-mono text-[10px] font-black sm:text-[11px]', theme.badge)}>
          <Package size={10} className="hidden sm:inline" />
          {theme.label}
        </span>
        {brand !== '' && (
          <span className="max-w-[55%] truncate rounded-md bg-slate-100 px-1.5 py-0.5 text-[10px] font-bold text-slate-700 dark:bg-slate-800 dark:text-slate-300">
            {brand}
          </span>
        )}
      </div>
      <h4 className="line-clamp-2 text-[11px] font-extrabold leading-snug text-slate-900 dark:text-white sm:text-[13px]">
        {product.name}
      </h4>
      <div className="flex flex-wrap items-center gap-1">
        {partNumber !== '' && (
          <span className="truncate rounded bg-blue-50 px-1.5 py-0.5 font-mono text-[10px] font-bold text-blue-700 dark:bg-blue-950/50 dark:text-blue-300" dir="ltr">
            {partNumber}
          </span>
        )}
        {size !== '' && (
          <span className="truncate rounded bg-violet-50 px-1.5 py-0.5 font-mono text-[10px] font-bold text-violet-700 dark:bg-violet-950/50 dark:text-violet-300">
            {size}
          </span>
        )}
      </div>
    </div>
  );
};

const ExplorerCardFooter: FC<{
  product: Product;
  mode: 'sale' | 'purchase' | 'quotation';
  price: number;
  showTransfer: boolean;
  onSelect: (product: Product) => void;
  onViewProduct: (product: Product) => void;
  onRequestFromBranch: (product: Product) => void;
}> = ({ product, mode, price, showTransfer, onSelect, onViewProduct, onRequestFromBranch }) => (
  <div
    className="flex items-center justify-between gap-1 border-t border-[var(--app-border)]/70 bg-slate-50/70 px-2 py-1.5 dark:bg-slate-900/50 sm:px-3"
    onClick={e => { e.stopPropagation(); }}
  >
    <span
      dir="ltr"
      className={cn(
        'truncate font-mono text-[11px] font-black sm:text-sm',
        mode === 'purchase'
          ? 'text-violet-700 dark:text-violet-400'
          : 'text-emerald-700 dark:text-emerald-400'
      )}
    >
      {formatCurrency(price, 'SAR')}
    </span>
    <div className="flex shrink-0 items-center gap-0.5 sm:gap-1">
      {showTransfer && (
        <button
          type="button"
          onClick={() => { onRequestFromBranch(product); }}
          title="طلب تحويل من فرع آخر"
          className="rounded-md bg-indigo-100 p-1 text-indigo-700 hover:bg-indigo-600 hover:text-white dark:bg-indigo-900/50 dark:text-indigo-300"
        >
          <GitBranch size={12} />
        </button>
      )}
      <button
        type="button"
        onClick={() => { onViewProduct(product); }}
        title="تفاصيل الصنف"
        className="rounded-md bg-slate-100 p-1 text-slate-600 hover:bg-blue-600 hover:text-white dark:bg-slate-800 dark:text-slate-300"
      >
        <Eye size={12} />
      </button>
      <button
        type="button"
        onClick={() => { onSelect(product); }}
        title="اختيار الصنف"
        className="rounded-md bg-blue-600 p-1 text-white hover:bg-blue-700"
      >
        <Plus size={12} />
      </button>
    </div>
  </div>
);

const ProductExplorerCard: FC<{
  product: Product;
  effectiveBranchId: string | null;
  mode: 'sale' | 'purchase' | 'quotation';
  onSelect: (product: Product) => void;
  onViewProduct: (product: Product) => void;
  onRequestFromBranch: (product: Product) => void;
}> = ({ product, effectiveBranchId, mode, onSelect, onViewProduct, onRequestFromBranch }) => {
  const availability = summarizeProductBranchAvailability(product, effectiveBranchId);
  const stock = effectiveBranchId !== null ? availability.currentBranchQty : product.stock_quantity;
  const hasOtherBranch = availability.otherBranchesQty > 0;
  const theme = getCardTheme(stock, hasOtherBranch);

  return (
    <div
      role="button"
      tabIndex={0}
      onClick={() => { onSelect(product); }}
      onKeyDown={e => {
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          onSelect(product);
        }
      }}
      className={cn(
        'group relative flex cursor-pointer flex-col justify-between overflow-hidden rounded-xl border bg-[var(--app-surface)] shadow-xs transition-all hover:-translate-y-0.5 hover:shadow-md',
        theme.border
      )}
    >
      <div className={`h-1.5 w-full bg-gradient-to-l ${theme.bar}`} />
      <ExplorerCardBody product={product} theme={theme} />
      <ExplorerCardFooter
        product={product}
        mode={mode}
        price={resolvePrice(product, mode)}
        showTransfer={stock <= 0 && hasOtherBranch}
        onSelect={onSelect}
        onViewProduct={onViewProduct}
        onRequestFromBranch={onRequestFromBranch}
      />
    </div>
  );
};

export const ProductSelectionCardsGrid: FC<ProductSelectionCardsGridProps> = ({
  products,
  isLoading,
  effectiveBranchId,
  mode,
  onSelect,
  onViewProduct,
  onRequestFromBranch,
}) => {
  if (isLoading) {
    return (
      <div className="flex flex-1 items-center justify-center p-10 text-xs font-bold text-slate-400">
        جاري تحميل المنتجات...
      </div>
    );
  }
  if (products.length === 0) {
    return (
      <div className="flex flex-1 flex-col items-center justify-center gap-2 p-10 text-sm font-bold text-slate-400">
        <Sparkles size={24} className="text-slate-300" />
        <span>لا توجد نتائج مطابقة</span>
      </div>
    );
  }

  return (
    <div className="custom-scrollbar flex-1 overflow-y-auto p-2 sm:p-3">
      <div className="grid grid-cols-3 gap-1.5 sm:gap-3">
        {products.map(product => (
          <ProductExplorerCard
            key={product.id}
            product={product}
            effectiveBranchId={effectiveBranchId}
            mode={mode}
            onSelect={onSelect}
            onViewProduct={onViewProduct}
            onRequestFromBranch={onRequestFromBranch}
          />
        ))}
      </div>
    </div>
  );
};

export default ProductSelectionCardsGrid;
