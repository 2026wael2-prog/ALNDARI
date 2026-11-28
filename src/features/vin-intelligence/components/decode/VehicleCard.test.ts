import { describe, it, expect } from 'vitest';
import { buildEditedVehicleInfo } from './VehicleCard';
import type { VehicleInfo } from '../../types';

const baseVehicle: VehicleInfo = {
  id: 'veh-123',
  make: 'Toyota',
  model: 'Corolla',
  submodel: 'XLI',
  year: 2018,
  yearStart: 2018,
  yearEnd: 2018,
  engine: '1.8',
  displacement: '1.8',
  transmission: 'تماتيك',
  driveType: 'سنجل',
  market: 'خليجي',
  fuelType: 'بنزين',
  bodyType: 'صالون',
};

describe('buildEditedVehicleInfo', () => {
  it('canonicalizes Arabic make and model and fixes inverted years', () => {
    const updated = buildEditedVehicleInfo(baseVehicle, {
      make: 'تويوتا',
      model: 'كامري',
      submodel: 'GLX',
      yearStart: '2020',
      yearEnd: '2015',
      engine: '2AR-FE',
      displacement: '2.5',
      transmission: 'تماتيك',
      drive: 'سنجل',
      market: 'خليجي',
      fuel: 'بنزين',
      bodyType: 'صالون',
    });

    expect(updated.make).toBe('Toyota');
    expect(updated.model).toBe('Camry');
    expect(updated.yearStart).toBe(2015);
    expect(updated.yearEnd).toBe(2020);
    expect(updated.year).toBe(2015);
    // Identity changed (Corolla 2018 -> Camry 2015-2020) so stale id must be cleared
    expect(updated.id).toBeUndefined();
  });

  it('preserves vehicle id when only trim/market/engine metadata changes', () => {
    const updated = buildEditedVehicleInfo(baseVehicle, {
      make: 'تويوتا',
      model: 'كورولا',
      submodel: 'GLI',
      yearStart: '2018',
      yearEnd: '2018',
      engine: '2ZR-FE',
      displacement: '1.8',
      transmission: 'CVT',
      drive: 'دفع أمامي',
      market: 'وارد ياباني',
      fuel: 'بنزين',
      bodyType: 'سيدان',
    });

    expect(updated.make).toBe('Toyota');
    expect(updated.model).toBe('Corolla');
    expect(updated.id).toBe('veh-123');
    expect(updated.submodel).toBe('GLI');
    expect(updated.market).toBe('وارد ياباني');
  });
});
