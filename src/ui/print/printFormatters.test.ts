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

  it('strips embedded part numbers, SKUs, and product codes before taking the first 3 words', () => {
    expect(truncatePrintProductName('04465-0K240 فحمات فرامل أمامي تويوتا هايلكس')).toBe(
      'فحمات فرامل أمامي'
    );
    expect(
      truncatePrintProductName('فحمات 54840-1E000 فرامل أمامي يمين', 3, {
        partNumber: '54840-1E000',
        sku: '001-02075',
      })
    ).toBe('فحمات فرامل أمامي');
    expect(truncatePrintProductName('AZ-8UTYZ4CC باكن غطاء نيسان نفارا')).toBe('باكن غطاء نيسان');
    expect(truncatePrintProductName('والات نار نيسان حوض KA24 ممتاز')).toBe('والات نار نيسان');
    expect(truncatePrintProductName('1016521 مرايا باب كنتر الملكة')).toBe('مرايا باب كنتر');
  });
});
