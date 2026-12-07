import React from 'react';
import { Search, Trash2 } from 'lucide-react';
import type { SalesCartItem } from '../../store';

import { EntityInfoDot } from '../../../entity-inspector';
import { CalculatorInput } from '@/ui/common/CalculatorInput';

interface InvoiceRowProps {
  item: SalesCartItem;
  index: number;
  showDiscount: boolean;
  onUpdate: (index: number, field: keyof SalesCartItem, value: string | number) => void;
  onKeyDown: (
    e: React.KeyboardEvent<HTMLInputElement>,
    rowIndex: number,
    field: keyof SalesCartItem | 'total'
  ) => void;
  onRemove: (index: number) => void;
  onOpenSearch: (index: number, query: string) => void;
}

type NumberField = 'quantity' | 'price' | 'discount';

interface NumberInputProps {
  value: number;
  field: NumberField;
  index: number;
  onUpdate: InvoiceRowProps['onUpdate'];
  onKeyDown: InvoiceRowProps['onKeyDown'];
  className?: string;
  placeholder: string;
}

const NumberInput: React.FC<NumberInputProps> = ({
  value,
  field,
  index,
  onUpdate,
  onKeyDown,
  className = '',
  placeholder,
}) => (
  <CalculatorInput
    value={value}
    onValueChange={val => {
      onUpdate(index, field, val);
    }}
    onKeyDown={event => {
      onKeyDown(event, index, field);
    }}
    allowNegative={false}
    compact={true}
    data-row-index={index}
    data-col-field={field}
    wrapperClassName="h-full"
    className={`h-full w-full bg-transparent p-2 text-center font-mono text-sm font-bold outline-none max-md:p-1.5 md:text-base ${className}`}
    placeholder={placeholder}
  />
);

interface ProductNameCellProps {
  item: SalesCartItem;
  index: number;
  onUpdate: InvoiceRowProps['onUpdate'];
  onKeyDown: InvoiceRowProps['onKeyDown'];
  onOpenSearch: InvoiceRowProps['onOpenSearch'];
}

const ProductNameCell: React.FC<ProductNameCellProps> = ({
  item,
  index,
  onUpdate,
  onKeyDown,
  onOpenSearch,
}) => {
  const stockedWarehouses = (item.warehouse_distribution ?? []).filter(w => (w.quantity ?? 0) > 0);
  const showSourceSelector = Boolean(item.productId) && stockedWarehouses.length > 0;

  return (
    <td className="border-l p-0 dark:border-slate-800">
      <div className="flex flex-col">
        <div className="group/cell flex items-center gap-1.5 px-3 max-md:px-1.5">
          {item.productId && (
            <EntityInfoDot type="product" id={item.productId} label={item.name} size="xs" />
          )}
          <input
            type="text"
            value={item.name}
            data-row-index={index}
            data-col-field="name"
            onKeyDown={event => {
              onKeyDown(event, index, 'name');
            }}
            onClick={() => {
              onOpenSearch(index, item.name || '');
            }}
            readOnly
            className="flex-1 cursor-pointer bg-transparent py-2.5 text-right text-sm font-bold text-gray-800 outline-none placeholder:text-gray-300 dark:text-slate-100 dark:placeholder:text-slate-600 max-md:py-2"
            placeholder="اختر صنفاً..."
          />
          <Search
            size={14}
            className="text-gray-400 opacity-0 transition-opacity group-hover/cell:opacity-100 max-md:opacity-100"
          />
        </div>
        {(showSourceSelector || item.sourceWarehouseId) && (
          <div className="flex items-center gap-1.5 px-3 pb-1.5 max-md:px-1.5">
            <select
              value={item.sourceWarehouseId || ''}
              onChange={e => {
                const whId = e.target.value;
                onUpdate(index, 'sourceWarehouseId', whId);
              }}
              className={`rounded-md border px-1.5 py-0.5 text-[10px] font-bold outline-none transition-colors ${
                item.sourceWarehouseId
                  ? 'border-indigo-300 bg-indigo-50 text-indigo-700 dark:border-indigo-700 dark:bg-indigo-950/60 dark:text-indigo-300'
                  : 'border-gray-200 bg-gray-50 text-gray-500 dark:border-slate-700 dark:bg-slate-800/60 dark:text-slate-400'
              }`}
              title="اختر مستودع التسليم (الافتراضي: مستودع الفرع الحالي، أو اختر مستودع فرع آخر للتسليم البيني الآلي)"
            >
              <option value="">مخزن الفرع الافتراضي</option>
              {stockedWarehouses.map(w => (
                <option key={w.warehouse_id} value={w.warehouse_id}>
                  تسليم من: {w.warehouse_name} ({w.quantity})
                </option>
              ))}
            </select>
          </div>
        )}
      </div>
    </td>
  );
};

const InvoiceRow: React.FC<InvoiceRowProps> = ({
  item,
  index,
  showDiscount,
  onUpdate,
  onKeyDown,
  onRemove,
  onOpenSearch,
}) => {
  const total = item.quantity * item.price - (showDiscount ? item.discount || 0 : 0);

  const handleTotalChange = (newTotal: number) => {
    const currentQty = item.quantity || 1;
    const discount = showDiscount ? item.discount || 0 : 0;
    if (item.quantity === 0) {
      onUpdate(index, 'quantity', 1);
      onUpdate(index, 'price', newTotal + discount);
    } else {
      const newPrice = Math.max(0, (newTotal + discount) / currentQty);
      onUpdate(index, 'price', Number(newPrice.toFixed(4)));
    }
  };

  return (
    <tr
      data-inspect-type={item.productId ? 'product' : undefined}
      data-inspect-id={item.productId || undefined}
      className="group h-11 transition-colors hover:bg-blue-50/50 dark:hover:bg-blue-900/10 max-md:h-9"
    >
      <td className="border-l p-2 text-center font-mono text-xs font-bold text-gray-400 dark:border-slate-800 dark:text-slate-500 max-md:hidden max-md:p-1">
        {index + 1}
      </td>
      <ProductNameCell
        item={item}
        index={index}
        onUpdate={onUpdate}
        onKeyDown={onKeyDown}
        onOpenSearch={onOpenSearch}
      />
      <td className="border-l p-0 dark:border-slate-800">
        <NumberInput
          value={item.quantity}
          field="quantity"
          index={index}
          onUpdate={onUpdate}
          onKeyDown={onKeyDown}
          placeholder="0"
          className="text-gray-900 focus:bg-blue-50 dark:text-white dark:focus:bg-slate-800"
        />
      </td>
      <td className="border-l p-0 dark:border-slate-800">
        <NumberInput
          value={item.price}
          field="price"
          index={index}
          onUpdate={onUpdate}
          onKeyDown={onKeyDown}
          className="text-emerald-600 focus:bg-emerald-50 dark:text-emerald-400 dark:focus:bg-slate-800"
          placeholder="0.00"
        />
      </td>
      {showDiscount && (
        <td className="border-l p-0 dark:border-slate-800">
          <NumberInput
            value={item.discount}
            field="discount"
            index={index}
            onUpdate={onUpdate}
            onKeyDown={onKeyDown}
            className="text-rose-500 focus:bg-rose-50 dark:focus:bg-slate-800"
            placeholder="0"
          />
        </td>
      )}
      <td className="border-l bg-gray-50/50 p-0 dark:border-slate-800 dark:bg-slate-800/30">
        <CalculatorInput
          value={total !== 0 ? Number(total.toFixed(2)) : 0}
          onValueChange={val => {
            handleTotalChange(val);
          }}
          onKeyDown={event => {
            onKeyDown(event, index, 'total');
          }}
          allowNegative={false}
          compact={true}
          data-row-index={index}
          data-col-field="total"
          wrapperClassName="h-full"
          className="h-full w-full bg-transparent p-2 text-left font-mono text-sm font-bold text-gray-900 outline-none transition-colors focus:bg-blue-50 dark:text-white dark:focus:bg-slate-800 max-md:p-1.5 md:text-base"
          placeholder="0.00"
          title="يمكنك تعديل إجمالي الصنف مباشرة أو استخدام العمليات الحسابية (+ - × ÷) وسيتم تعديل سعر الوحدة تلقائياً"
        />
      </td>
      <td className="p-0">
        <button
          onClick={() => {
            onRemove(index);
          }}
          aria-label="حذف السطر"
          className="flex h-full w-full items-center justify-center text-gray-300 transition-all hover:bg-rose-50 hover:text-rose-600 dark:text-slate-600 dark:hover:bg-rose-950/30"
        >
          <Trash2 size={15} />
        </button>
      </td>
    </tr>
  );
};

export default InvoiceRow;
