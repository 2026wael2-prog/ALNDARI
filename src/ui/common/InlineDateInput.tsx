import React, { useEffect, useState } from 'react';

interface InlineDateInputProps {
  id?: string;
  value: string;
  onChange: (isoDate: string) => void;
  className?: string;
  ariaLabel?: string;
}

const isValidIsoDate = (val: string): boolean => {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(val);
  if (!match) return false;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (year < 2000 || year > 2100 || month < 1 || month > 12 || day < 1 || day > 31) return false;
  const dt = new Date(year, month - 1, day);
  return dt.getFullYear() === year && dt.getMonth() === month - 1 && dt.getDate() === day;
};

/**
 * Normalize Arabic/Persian numerals and slashes to ASCII YYYY-MM-DD while typing.
 */
const normalizeDateInput = (raw: string): string => {
  const ascii = raw
    .replace(/[٠-٩]/g, d => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/[۰-۹]/g, d => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)))
    .replace(/[/\\._\s]+/g, '-')
    .replace(/[^0-9-]/g, '');

  // If user typed 8 raw digits like 20261205, auto-insert hyphens -> 2026-12-05
  if (/^\d{8}$/.test(ascii)) {
    return `${ascii.slice(0, 4)}-${ascii.slice(4, 6)}-${ascii.slice(6, 8)}`;
  }
  return ascii.slice(0, 10);
};

/**
 * Smooth text-editable ISO date input (YYYY-MM-DD) without browser calendar popups.
 */
export const InlineDateInput: React.FC<InlineDateInputProps> = ({
  id,
  value,
  onChange,
  className = '',
  ariaLabel = 'تاريخ الفاتورة',
}) => {
  const [draft, setDraft] = useState(value);

  useEffect(() => {
    setDraft(value);
  }, [value]);

  const handleChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const next = normalizeDateInput(e.target.value);
    setDraft(next);
    if (isValidIsoDate(next)) {
      onChange(next);
    }
  };

  const handleBlur = () => {
    const normalized = normalizeDateInput(draft.trim());
    if (isValidIsoDate(normalized)) {
      setDraft(normalized);
      if (normalized !== value) onChange(normalized);
    } else {
      setDraft(value);
    }
  };

  return (
    <input
      id={id}
      type="text"
      inputMode="numeric"
      dir="ltr"
      maxLength={10}
      placeholder="YYYY-MM-DD"
      aria-label={ariaLabel}
      value={draft}
      onChange={handleChange}
      onBlur={handleBlur}
      className={className}
    />
  );
};

export default InlineDateInput;
