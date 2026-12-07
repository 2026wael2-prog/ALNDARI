import { beforeEach, describe, expect, it } from 'vitest';
import { useThemeStore } from './themeStore';

const root = (): HTMLElement => document.documentElement;
const readVar = (prop: string): string => root().style.getPropertyValue(prop);

describe('themeStore — application of official preset CSS variables', () => {
  beforeEach(() => {
    root().removeAttribute('style');
    delete root().dataset.corners;
    delete root().dataset.preset;
    root().classList.remove('dark');
  });

  it('applies Vibrant Modern blue/white/dark-yellow palette when mode is dark', () => {
    useThemeStore.getState().setPreset('espresso-cream-blue');
    useThemeStore.getState().setMode('dark');

    expect(root().classList.contains('dark')).toBe(true);
    expect(readVar('--app-bg')).toBe('#0b3d91');
    expect(readVar('--app-card')).toBe('#1251b5');
    expect(readVar('--app-surface-hover')).toBe('#1a63d6');
    expect(readVar('--app-text')).toBe('#ffffff');
    expect(readVar('--accent')).toBe('#facc15');
    expect(readVar('--slate-800')).toBe('18 81 181');
    expect(readVar('--slate-950')).toBe('7 42 102');

    useThemeStore.getState().setMode('light');
  });

  it('applies Espresso Brown, Cream, and Baby Blue palette in light mode', () => {
    useThemeStore.getState().setMode('light');
    useThemeStore.getState().setPreset('espresso-cream-blue');

    expect(readVar('--app-bg')).toBe('#f7f1e7');
    expect(readVar('--app-surface')).toBe('#fffdf9');
    expect(readVar('--app-card')).toBe('#fffdf9');
    expect(readVar('--accent')).toBe('#5c3a21');
    expect(readVar('--table-header-bg')).toBe('#c7e6fd');
    expect(root().dataset.corners).toBe('rounded');
  });

  it('switches to dark yellow --accent when toggleTheme moves from light to dark', () => {
    useThemeStore.getState().setPreset('espresso-cream-blue');
    useThemeStore.getState().setMode('light');
    expect(readVar('--accent')).toBe('#5c3a21');

    useThemeStore.getState().toggleTheme();

    expect(root().classList.contains('dark')).toBe(true);
    expect(useThemeStore.getState().theme).toBe('dark');
    expect(readVar('--accent')).toBe('#facc15');
    expect(useThemeStore.getState().accentColor).toBe('#facc15');

    useThemeStore.getState().setMode('light');
  });
});

describe('themeStore — uiLayout preference', () => {
  it('defaults to auto so the active preset decides the shell', () => {
    expect(useThemeStore.getState().uiLayout).toBe('auto');
  });

  it('persists the explicit shell choice in localStorage', () => {
    useThemeStore.getState().setUiLayout('classic');
    expect(useThemeStore.getState().uiLayout).toBe('classic');

    const raw = window.localStorage.getItem('al-zahra-appearance-storage');
    expect(raw).not.toBeNull();
    const persisted = JSON.parse(raw ?? '{}') as { state?: { uiLayout?: string } };
    expect(persisted.state?.uiLayout).toBe('classic');

    useThemeStore.getState().setUiLayout('auto');
  });
});
