import type { ThemePreset } from '../types';
import { PREMIUM_PRESETS } from './premiumPresets';
import { CURATED_PRESETS } from './curatedPresets';

export { normalize } from './normalize';
export type { RawTheme } from './normalize';
export { THEME_CATEGORIES } from './categories';
export { PREMIUM_PRESETS } from './premiumPresets';
export { CURATED_PRESETS } from './curatedPresets';

export const THEME_PRESETS: ThemePreset[] = [...PREMIUM_PRESETS, ...CURATED_PRESETS];
