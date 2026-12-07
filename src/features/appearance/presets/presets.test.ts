import { beforeEach, describe, expect, it } from 'vitest';
import { THEME_PRESETS } from './index';
import { useThemeStore } from '../../../lib/themeStore';
import type { ThemeCSSVars, ThemePreset } from '../types';

type DualModePreset = ThemePreset & { light: ThemeCSSVars; dark: ThemeCSSVars };

const isDualMode = (preset: ThemePreset): preset is DualModePreset =>
  preset.light !== undefined && preset.dark !== undefined;

const REQUIRED_READERS: ReadonlyArray<
  readonly [name: string, read: (vars: ThemeCSSVars) => string | undefined]
> = [
  ['--app-bg', v => v['--app-bg']],
  ['--app-surface', v => v['--app-surface']],
  ['--app-surface-hover', v => v['--app-surface-hover']],
  ['--app-border', v => v['--app-border']],
  ['--app-text', v => v['--app-text']],
  ['--app-text-secondary', v => v['--app-text-secondary']],
  ['--accent', v => v['--accent']],
];

/** WCAG 2.1 relative luminance */
const luminance = (hex: string): number => {
  const c = hex.replace('#', '');
  const [r, g, b] = [0, 2, 4]
    .map(i => parseInt(c.slice(i, i + 2), 16) / 255)
    .map(v => (v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4)));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};

const contrast = (a: string, b: string): number => {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
};

describe('theme presets (official default + 7 curated 60-30-10 themes)', () => {
  beforeEach(() => {
    document.documentElement.removeAttribute('style');
    delete document.documentElement.dataset.corners;
    delete document.documentElement.dataset.preset;
    document.documentElement.classList.remove('dark');
  });

  it('ships exactly 8 unique dual-mode presets with espresso-cream-blue first', () => {
    const ids = THEME_PRESETS.map(p => p.id);
    expect(new Set(ids).size).toBe(ids.length);
    expect(ids).toEqual([
      'espresso-cream-blue',
      'luxury-emerald-dark',
      'vibrant-modern-blue',
      'pro-commerce-navy',
      'dramatic-burgundy-lime',
      'creative-lavender-navy',
      'warm-natural-coffee',
      'calm-practical-sage',
    ]);
  });

  it('defines all 7 required CSS variables in BOTH light and dark modes for every preset', () => {
    const dualMode = THEME_PRESETS.filter(isDualMode);
    expect(dualMode).toHaveLength(8);

    for (const preset of dualMode) {
      for (const [name, read] of REQUIRED_READERS) {
        expect(read(preset.light) ?? '', `${preset.id}.light.${name}`).not.toBe('');
        expect(read(preset.dark) ?? '', `${preset.id}.dark.${name}`).not.toBe('');
      }
    }
  });

  it('meets WCAG AA across ALL 8 presets in BOTH light and dark modes (19 foreground/background pairs)', () => {
    const pairs: ReadonlyArray<readonly [string, keyof ThemeCSSVars, keyof ThemeCSSVars, number]> = [
      ['text vs bg', '--app-text', '--app-bg', 4.5],
      ['text vs surface', '--app-text', '--app-surface', 4.5],
      ['text vs hover', '--app-text', '--app-surface-hover', 4.5],
      ['text vs zebra', '--app-text', '--app-zebra', 4.5],
      ['text vs input', '--app-text', '--app-input-bg', 4.5],
      ['text vs selectedRow', '--app-text', '--table-selected-row', 4.5],
      ['secondary vs bg', '--app-text-secondary', '--app-bg', 4.5],
      ['secondary vs surface', '--app-text-secondary', '--app-surface', 4.5],
      ['accent vs surface', '--accent', '--app-surface', 4.5],
      ['accent vs bg', '--accent', '--app-bg', 4.5],
      ['interactive vs surface', '--interactive-blue', '--app-surface', 4.5],
      ['brandInk vs brand500', '--brand-ink', '--brand-500', 4.5],
      ['tableHeaderFg vs Bg', '--table-header-fg', '--table-header-bg', 4.5],
      ['sidebarText vs Bg', '--shell-sidebar-text', '--shell-sidebar-bg', 4.5],
      ['sidebarText vs ActiveBg', '--shell-sidebar-text', '--shell-sidebar-active-bg', 4.5],
      ['microText vs Bg', '--shell-micro-text', '--shell-micro-bg', 4.5],
      ['tabActiveFg vs Bg', '--shell-tab-active-fg', '--shell-tab-active-bg', 4.5],
    ];

    const failures: string[] = [];

    for (const preset of THEME_PRESETS.filter(isDualMode)) {
      const lightAccent = preset.light['--accent'];
      const lightAccentCr = contrast(lightAccent, '#ffffff');
      if (lightAccentCr < 4.5) {
        failures.push(`${preset.id}.light --accent (${lightAccent}) vs #ffffff = ${lightAccentCr.toFixed(2)}`);
      }

      for (const mode of ['light', 'dark'] as const) {
        const vars = mode === 'light' ? preset.light : preset.dark;
        for (const [label, fgK, bgK, min] of pairs) {
          const fg = vars[fgK];
          const bg = vars[bgK];
          if (!fg || !bg || !fg.startsWith('#') || !bg.startsWith('#')) continue;
          const ratio = contrast(fg, bg);
          if (ratio < min) {
            failures.push(`${preset.id}.${mode} ${label}: ${fg} on ${bg} = ${ratio.toFixed(2)} (min ${min})`);
          }
        }
        // Sidebar logo & section accents use --shell-sidebar-accent ?? --brand-500
        const sidebarAccent = vars['--shell-sidebar-accent'] ?? vars['--brand-500'];
        for (const [label, bgK] of [
          ['sidebarLogoAccent vs LogoBg', '--shell-sidebar-logo-bg'],
          ['sidebarSectionAccent vs Bg', '--shell-sidebar-bg'],
        ] as const) {
          const bg = vars[bgK];
          if (sidebarAccent && bg && sidebarAccent.startsWith('#') && bg.startsWith('#')) {
            const ratio = contrast(sidebarAccent, bg);
            if (ratio < 3.0) {
              failures.push(`${preset.id}.${mode} ${label}: ${sidebarAccent} on ${bg} = ${ratio.toFixed(2)} (min 3.0)`);
            }
          }
        }
      }
    }

    expect(failures, failures.join('\n')).toEqual([]);
  });

  it('switches sequentially across all 8 presets with zero CSS token leakage', () => {
    const root = document.documentElement;

    for (const preset of THEME_PRESETS) {
      useThemeStore.getState().setPreset(preset.id);
      expect(root.dataset.preset).toBe(preset.id);
      const expectedMode = preset.defaultMode ?? useThemeStore.getState().theme;
      expect(root.classList.contains('dark')).toBe(expectedMode === 'dark');
    }

    // Returning to espresso-cream-blue must clear all --shell-* tokens completely
    useThemeStore.getState().setMode('light');
    useThemeStore.getState().setPreset('espresso-cream-blue');
    expect(root.style.getPropertyValue('--shell-sidebar-bg')).toBe('');
    expect(root.style.getPropertyValue('--shell-header-bg')).toBe('');
    expect(root.style.getPropertyValue('--shell-tab-active-bg')).toBe('');
    expect(root.style.getPropertyValue('--app-bg')).toBe('#f7f1e7');
  });
});
