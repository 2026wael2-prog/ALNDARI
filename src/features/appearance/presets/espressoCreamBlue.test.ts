import { beforeEach, describe, expect, it } from 'vitest';
import { THEME_PRESETS } from './index';
import { useThemeStore } from '../../../lib/themeStore';

const preset = THEME_PRESETS.find(p => p.id === 'espresso-cream-blue');

describe('espresso-cream-blue official theme preset (Light: Brown/Cream/Blue · Dark: Vibrant Blue/White/Dark-Yellow)', () => {
  beforeEach(() => {
    document.documentElement.removeAttribute('style');
    delete document.documentElement.dataset.corners;
    delete document.documentElement.dataset.preset;
    document.documentElement.classList.remove('dark');
  });

  it('is the #1 primary default preset in THEME_PRESETS and themeStore', () => {
    expect(preset).toBeDefined();
    if (!preset) return;

    expect(THEME_PRESETS).toHaveLength(8);
    expect(THEME_PRESETS[0]?.id).toBe('espresso-cream-blue');
    expect(useThemeStore.getInitialState().activePresetId).toBe('espresso-cream-blue');
    expect(useThemeStore.getInitialState().accentColor).toBe('#5c3a21');
    expect(preset.category).toBe('premium');
    expect(preset.layout).toBe('modern');
    expect(preset.corners).toBe('rounded');
    expect(preset.light).toBeDefined();
    expect(preset.dark).toBeDefined();
  });

  it('preserves Cream canvas, Espresso Brown accent, and Baby Blue table header in light mode', () => {
    useThemeStore.getState().setMode('light');
    useThemeStore.getState().setPreset('espresso-cream-blue');

    const root = document.documentElement;
    expect(root.dataset.preset).toBe('espresso-cream-blue');
    expect(root.dataset.corners).toBe('rounded');
    expect(root.style.getPropertyValue('--app-bg')).toBe('#f7f1e7');
    expect(root.style.getPropertyValue('--app-surface')).toBe('#fffdf9');
    expect(root.style.getPropertyValue('--app-text')).toBe('#0d0704');
    expect(root.style.getPropertyValue('--app-text-secondary')).toBe('#2b180c');
    expect(root.style.getPropertyValue('--accent')).toBe('#5c3a21');
    expect(root.style.getPropertyValue('--table-header-bg')).toBe('#c7e6fd');
    expect(root.style.getPropertyValue('--table-header-fg')).toBe('#0a0502');
  });

  it('applies Vibrant Modern dark palette (60% Electric Blue, 30% White, 10% Dark Yellow) in dark mode', () => {
    useThemeStore.getState().setPreset('espresso-cream-blue');
    useThemeStore.getState().setMode('dark');

    const root = document.documentElement;
    expect(root.classList.contains('dark')).toBe(true);
    expect(root.style.getPropertyValue('--app-bg')).toBe('#0b3d91');
    expect(root.style.getPropertyValue('--app-surface')).toBe('#1251b5');
    expect(root.style.getPropertyValue('--app-text')).toBe('#ffffff');
    expect(root.style.getPropertyValue('--app-text-secondary')).toBe('#eef6ff');
    expect(root.style.getPropertyValue('--accent')).toBe('#facc15');
    expect(root.style.getPropertyValue('--brand-500')).toBe('#eab308');
    expect(root.style.getPropertyValue('--table-header-bg')).toBe('#082f73');
    expect(root.style.getPropertyValue('--table-header-fg')).toBe('#ffffff');
    expect(root.style.getPropertyValue('--slate-800')).toBe('18 81 181');

    useThemeStore.getState().setMode('light');
  });
});
