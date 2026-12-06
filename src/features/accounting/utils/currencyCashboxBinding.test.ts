import { describe, it, expect } from 'vitest';
import {
  doesAccountMatchCurrency,
  filterAccountsByCurrency,
  resolveCashboxForCurrency,
  type CurrencyBindableAccount,
} from './currencyCashboxBinding';

const SAR_CASHBOX: CurrencyBindableAccount = {
  id: 'acc-sar-cash',
  code: '101007',
  name_ar: 'صندوق الريال السعودي',
  currency_code: 'SAR',
  cashbox_id: 'cb-sar',
};

const YER_CASHBOX: CurrencyBindableAccount = {
  id: 'acc-yer-cash',
  code: '101006',
  name_ar: 'صندوق الريال اليمني',
  currency_code: 'YER',
  cashbox_id: 'cb-yer',
};

const BUSAIRI_YER: CurrencyBindableAccount = {
  id: 'acc-busairi-yer',
  code: '103010',
  name_ar: 'صرافة البسيري - يمني',
  currency_code: 'YER',
};

const BUSAIRI_SAR: CurrencyBindableAccount = {
  id: 'acc-busairi-sar',
  code: '103011',
  name_ar: 'صرافة البسيري - سعودي',
  currency_code: 'SAR',
};

const ALL_ACCOUNTS = [BUSAIRI_SAR, BUSAIRI_YER, SAR_CASHBOX, YER_CASHBOX];

describe('currencyCashboxBinding', () => {
  it('prefers cashbox (101*) over exchange company (103*) when switching currency', () => {
    expect(resolveCashboxForCurrency(ALL_ACCOUNTS, 'YER')?.id).toBe(YER_CASHBOX.id);
    expect(resolveCashboxForCurrency(ALL_ACCOUNTS, 'SAR')?.id).toBe(SAR_CASHBOX.id);
  });

  it('auto-switches cashbox when current cashbox belongs to a different currency', () => {
    // Switching invoice/bond from SAR -> YER replaces SAR cashbox with YER cashbox
    expect(resolveCashboxForCurrency(ALL_ACCOUNTS, 'YER', SAR_CASHBOX.id)?.id).toBe(
      YER_CASHBOX.id
    );
    // Switching from YER -> SAR replaces YER exchange with SAR cashbox
    expect(resolveCashboxForCurrency(ALL_ACCOUNTS, 'SAR', BUSAIRI_YER.id)?.id).toBe(
      SAR_CASHBOX.id
    );
  });

  it('preserves user-chosen exchange company when currency already matches', () => {
    expect(resolveCashboxForCurrency(ALL_ACCOUNTS, 'YER', BUSAIRI_YER.id)?.id).toBe(
      BUSAIRI_YER.id
    );
    expect(resolveCashboxForCurrency(ALL_ACCOUNTS, 'SAR', BUSAIRI_SAR.id)?.id).toBe(
      BUSAIRI_SAR.id
    );
  });

  it('strictly filters accounts by active currency and falls back only if empty', () => {
    expect(filterAccountsByCurrency(ALL_ACCOUNTS, 'YER').map(a => a.id)).toEqual([
      BUSAIRI_YER.id,
      YER_CASHBOX.id,
    ]);
    expect(filterAccountsByCurrency(ALL_ACCOUNTS, 'SAR').map(a => a.id)).toEqual([
      BUSAIRI_SAR.id,
      SAR_CASHBOX.id,
    ]);
    expect(doesAccountMatchCurrency(YER_CASHBOX, 'YER')).toBe(true);
    expect(doesAccountMatchCurrency(YER_CASHBOX, 'SAR')).toBe(false);
  });
});
