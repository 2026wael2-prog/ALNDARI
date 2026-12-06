import { describe, it, expect } from 'vitest';
import { truncatePrintProductName } from './printFormatters';

describe('truncatePrintProductName', () => {
  it('returns only the first 3 words for long product names', () => {
    expect(truncatePrintProductName('فلتر زيت مكينة هايلكس اصلي ياباني 2020')).toBe('فلتر زيت مكينة');
    expect(truncatePrintProductName('  مساعد   أمامي  يمين   لاندكروزر  ')).toBe('مساعد أمامي يمين');
  });

  it('preserves names with 3 or fewer words and handles empty values', () => {
    expect(truncatePrintProductName('بطارية هانكوك 70')).toBe('بطارية هانكوك 70');
    expect(truncatePrintProductName('بواجي')).toBe('بواجي');
    expect(truncatePrintProductName('')).toBe('');
    expect(truncatePrintProductName(null)).toBe('');
  });
});
