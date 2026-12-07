import { create } from 'zustand';
import { persist } from 'zustand/middleware';
import { THEME_PRESETS } from '../features/appearance/constants';
import { APP_BORDER_TIER_VARS, CLASSIC_CHROME_VARS, MIZAN_NIGHT_SLATE_VARS } from '../features/appearance/classicTokens';
import type { ThemeCSSVars } from '../features/appearance/types';

export type ThemeMode = 'light' | 'dark' | 'system';

/**
 * شكل الهيكل العام للواجهة:
 * - 'auto'    : يتبع ما يقترحه الثيم النشط (ThemePreset.layout) — الافتراضي.
 * - 'modern'  : شريط جانبي + ترويسة (الشكل الحالي دائماً).
 * - 'classic' : قوائم + شريط أوامر مكتبي (يُطبَّق على lg = 1024px فأعلى فقط).
 */
export type UiLayout = 'auto' | 'modern' | 'classic';

interface ThemeSettings {
  accentColor: string;
  font: string;
  radius: number;
  fontSize: number;
  shadowStrength: number;
  glassBlur: number;
  glassOpacity: number;
}

interface ThemeState {
  mode: ThemeMode;
  theme: 'light' | 'dark';
  activePresetId: string;

  accentColor: string;
  font: string;
  radius: number;
  fontSize: number;
  shadowStrength: number;
  glassBlur: number;
  glassOpacity: number;

  draftSettings: ThemeSettings;

  uiLayout: UiLayout;

  setMode: (mode: ThemeMode) => void;
  setPreset: (id: string) => void;
  setUiLayout: (layout: UiLayout) => void;

  setDraftAccentColor: (color: string) => void;
  setDraftFont: (font: string) => void;
  setDraftRadius: (radius: number) => void;
  setDraftFontSize: (size: number) => void;
  setDraftShadowStrength: (strength: number) => void;
  setDraftGlassBlur: (blur: number) => void;
  setDraftGlassOpacity: (opacity: number) => void;

  saveAppearanceSettings: () => void;
  revertAppearanceSettings: () => void;

  initializeTheme: () => void;
  toggleTheme: () => void;
}

const applyTheme = (mode: ThemeMode): 'light' | 'dark' => {
  if (typeof window === 'undefined' || typeof document === 'undefined') {
    return mode === 'dark' ? 'dark' : 'light';
  }

  const themeToApply =
    mode === 'system'
      ? window.matchMedia('(prefers-color-scheme: dark)').matches
        ? 'dark'
        : 'light'
      : mode;
  document.documentElement.classList.toggle('dark', themeToApply === 'dark');
  return themeToApply;
};

const applyAccent = (color: string) =>
  typeof document !== 'undefined' && document.documentElement.style.setProperty('--accent', color);
const applyFont = (font: string) =>
  typeof document !== 'undefined' &&
  document.documentElement.style.setProperty('--font-sans', font);
const applyRadius = (radius: number) =>
  typeof document !== 'undefined' &&
  document.documentElement.style.setProperty('--radius', `${radius}rem`);
const applyFontSize = (size: number) =>
  typeof document !== 'undefined' &&
  document.documentElement.style.setProperty('--app-font-size', `${size}px`);
const applyShadowStrength = (strength: number) =>
  typeof document !== 'undefined' &&
  document.documentElement.style.setProperty('--shadow-strength', strength.toString());
const applyGlassBlur = (blur: number) =>
  typeof document !== 'undefined' &&
  document.documentElement.style.setProperty('--glass-blur', `${blur}px`);
const applyGlassOpacity = (opacity: number) =>
  typeof document !== 'undefined' &&
  document.documentElement.style.setProperty('--glass-opacity', opacity.toString());

let themeMediaQueryCleanup: (() => void) | null = null;

/**
 * تحميل ملف CSS الخاص بالثيمات الثقيلة غير الافتراضية عند الطلب فقط (Lazy Theme Stylesheets)
 * لتقليل حجم CSS الأولي وتقصير وقت Parse/Recalc Style عند الإقلاع.
 * الثيم الافتراضي (espresso-cream-blue) يبقى مضمّناً في index.css لمنع أي وميض (FOUC).
 */
const loadedThemeStylesheets = new Set<string>();
const LAZY_THEME_LOADERS: Record<string, () => Promise<unknown>> = {};

const ensureThemeStylesheetLoaded = (presetId: string): void => {
  if (typeof document === 'undefined' || loadedThemeStylesheets.has(presetId)) return;
  const loader = Object.prototype.hasOwnProperty.call(LAZY_THEME_LOADERS, presetId)
    ? LAZY_THEME_LOADERS[presetId]
    : undefined;
  if (!loader) return;
  loadedThemeStylesheets.add(presetId);
  void loader().catch(() => {
    loadedThemeStylesheets.delete(presetId);
  });
};

/**
 * Generates a tailored dark theme palette for single-mode light presets
 * so each theme has a distinct, beautiful dark mode background and surface
 * corresponding to its visual identity instead of falling back to blue.
 */
const deriveDarkThemeFromPreset = (preset: (typeof THEME_PRESETS)[0]) => {
  const accent = preset.accent || (preset.colors && preset.colors[0]) || '#10b981';
  // category معرّف أصلاً في ThemePreset — لا حاجة لأي cast
  const category = preset.category ?? 'classic';

  if (category === 'beige') {
    return {
      '--app-bg': '#120d09',
      '--app-surface': '#1a130e',
      '--app-surface-hover': '#261d15',
      '--app-border': '#382b20',
      '--app-text': '#fdf6ed',
      '--app-text-secondary': '#d4a574',
      '--accent': accent,
    };
  }

  if (category === 'nature') {
    return {
      '--app-bg': '#04140c',
      '--app-surface': '#092215',
      '--app-surface-hover': '#0f3320',
      '--app-border': '#174d30',
      '--app-text': '#ecfdf5',
      '--app-text-secondary': '#6ee7b7',
      '--accent': accent,
    };
  }

  if (category === 'royal' || category === 'artistic') {
    return {
      '--app-bg': '#0d071a',
      '--app-surface': '#170d2c',
      '--app-surface-hover': '#241544',
      '--app-border': '#362066',
      '--app-text': '#faf5ff',
      '--app-text-secondary': '#c084fc',
      '--accent': accent,
    };
  }

  if (category === 'bold' || category === 'seasonal') {
    return {
      '--app-bg': '#13080a',
      '--app-surface': '#1f0d11',
      '--app-surface-hover': '#2f141a',
      '--app-border': '#441e26',
      '--app-text': '#fff1f2',
      '--app-text-secondary': '#fb7185',
      '--accent': accent,
    };
  }

  // Universal Deep Charcoal OLED Dark for classic, corporate, accounting and others
  return {
    '--app-bg': '#09090b',
    '--app-surface': '#141417',
    '--app-surface-hover': '#1f1f24',
    '--app-border': '#27272a',
    '--app-text': '#fafafa',
    '--app-text-secondary': '#a1a1aa',
    '--accent': accent,
  };
};

// مفاتيح اختيارية لا يحددها كل ثيم — تُمسح قبل كل تطبيق لمنع تسرّب قيم الثيم السابق.
// ملاحظة: لا تُضمَّن --glass-* هنا لأنها تُدار من إعدادات المستخدم (applyGlassBlur/Opacity)
// ولا يعرّفها أي ثيم، ومسحها هنا يفقد إعداد الزجاج عند تبديل الوضع.
const OPTIONAL_VARS = [
  '--app-card',
  '--app-grid',
  '--app-zebra',
  '--brand-500',
  '--brand-ink',
  '--brand-600',
  '--brand-700',
  '--secondary-gold',
  '--accent-gold-yellow',
  '--app-input-bg',
  '--table-header-bg',
  '--table-header-fg',
  '--table-header-border',
  '--table-selected-row',
  '--field-modified-bg',
  '--interactive-blue',
  // طبقة القشرة الموحّدة للثيمات المنسّقة 60-30-10 — تُمسح بالكامل عند التبديل لمنع أي تسرّب
  '--shell-sidebar-bg',
  '--shell-sidebar-logo-bg',
  '--shell-sidebar-border',
  '--shell-sidebar-text',
  '--shell-sidebar-active-bg',
  '--shell-sidebar-active-border',
  '--shell-sidebar-accent',
  '--shell-header-bg',
  '--shell-header-border',
  '--shell-header-text',
  '--shell-micro-bg',
  '--shell-micro-border',
  '--shell-micro-text',
  '--shell-tab-bar-bg',
  '--shell-tab-active-bg',
  '--shell-tab-active-fg',
  // درجات الحدود (خفيف / فاصل / عنصر تحكّم) — تُمسح كي تسقط الثيمات الأخرى
  // إلى --app-border فلا ترث ثقل حدود الميزان أو خفّتها.
  ...APP_BORDER_TIER_VARS,
  // توكنات قشرة الميزان الكلاسيكي — تُمسح أيضاً كي تسقط إلى قيمها الافتراضية في CSS
  ...CLASSIC_CHROME_VARS,
  // جسر لوحة slate الليلية — يُمسح كي تعود أصناف dark:bg-slate-* الحرفية
  // إلى ألوان Tailwind الأصلية عند الانتقال لثيم آخر (لا تسرّب دفء الميزان).
  ...MIZAN_NIGHT_SLATE_VARS,
] as const;

/**
 * يطبّق متغيرات الثيم مع سقوط تلقائي للمفاتيح الموسّعة:
 * --app-card ← --app-surface ، --app-grid ← --app-border
 */
const writeVars = (root: HTMLElement, vars: object) => {
  const entries = vars as Partial<ThemeCSSVars>;
  Object.entries(entries).forEach(([prop, value]) => {
    if (typeof value === 'string' && value.length > 0) root.style.setProperty(prop, value);
  });

  const surface = entries['--app-surface'];
  const border = entries['--app-border'];
  if (surface) root.style.setProperty('--app-card', entries['--app-card'] ?? surface);
  if (border) root.style.setProperty('--app-grid', entries['--app-grid'] ?? border);
};

// تطبيق CSS variables الخاصة بالثيم على DOM
const applyPresetCSSVars = (presetId: string, currentTheme: 'light' | 'dark') => {
  if (typeof document === 'undefined') return;

  const preset = THEME_PRESETS.find(p => p.id === presetId) ?? THEME_PRESETS[0];
  if (!preset) return;

  const root = document.documentElement;

  // منع تسّرُب القيم الاختيارية من الثيم السابق (تبديل ثيمات متتالٍ)
  OPTIONAL_VARS.forEach(prop => root.style.removeProperty(prop));
  // شكل الزوايا (كلاسيكي = شبه مربعة) يُدار عبر [data-corners] في index.css
  root.dataset.corners = preset.corners ?? 'rounded';
  root.dataset.preset = preset.id;
  ensureThemeStylesheetLoaded(preset.id);

  if (preset.light && preset.dark) {
    // اختيار المتغيرات بناءً على الوضع الحالي للباقات التي تدعم كلا الوضعين
    writeVars(root, currentTheme === 'dark' ? preset.dark : preset.light);
  } else if (preset.isDark) {
    // للباقات المخصصة للوضع الليلي
    if (currentTheme === 'dark') {
      writeVars(root, preset.cssVars);
    } else {
      // وضع نهاري أنيق للباقات الليلية عند التحويل للنهاري مع الحفاظ على لون التمييز
      writeVars(root, {
        '--app-bg': '#f8fafc',
        '--app-surface': '#ffffff',
        '--app-surface-hover': '#f1f5f9',
        '--app-border': '#e2e8f0',
        '--app-text': '#0f172a',
        '--app-text-secondary': '#475569',
        '--accent': preset.accent || '#10b981',
      });
    }
  } else {
    // للباقات النهارية
    if (currentTheme === 'light') {
      writeVars(root, preset.cssVars);
    } else {
      // تطبيق درجات ليلية متناسقة مع طبيعة وألوان الثيم المختار
      writeVars(root, deriveDarkThemeFromPreset(preset));
    }
  }
};

export const useThemeStore = create<ThemeState>()(
  persist(
    (set, get) => ({
      mode: 'light',
      theme: 'light',
      activePresetId: 'espresso-cream-blue',
      accentColor: '#5c3a21',
      font: 'Cairo',
      radius: 0.5,
      fontSize: 14,
      shadowStrength: 0.05,
      glassBlur: 10,
      glassOpacity: 0.1,
      uiLayout: 'auto',
      draftSettings: {
        accentColor: '#5c3a21',
        font: 'Cairo',
        radius: 0.5,
        fontSize: 14,
        shadowStrength: 0.05,
        glassBlur: 10,
        glassOpacity: 0.1,
      },

      initializeTheme: () => {
        const {
          mode,
          accentColor,
          font,
          radius,
          fontSize,
          shadowStrength,
          glassBlur,
          glassOpacity,
          activePresetId,
        } = get();

        const initialTheme = applyTheme(mode);
        // تطبيق CSS variables الثيم المحفوظ مع مراعاة الوضع الحالي
        applyPresetCSSVars(activePresetId, initialTheme);
        // تطبيق الإعدادات المحفوظة
        applyAccent(accentColor);
        applyFont(font);
        applyRadius(radius);
        applyFontSize(fontSize);
        applyShadowStrength(shadowStrength);
        applyGlassBlur(glassBlur);
        applyGlassOpacity(glassOpacity);

        set({
          theme: initialTheme,
          draftSettings: {
            accentColor,
            font,
            radius,
            fontSize,
            shadowStrength,
            glassBlur,
            glassOpacity,
          },
        });

        themeMediaQueryCleanup?.();

        const mediaQuery = window.matchMedia('(prefers-color-scheme: dark)');
        const handleThemeChange = (e: MediaQueryListEvent) => {
          if (get().mode === 'system') {
            const newTheme = e.matches ? 'dark' : 'light';
            document.documentElement.classList.toggle('dark', e.matches);
            applyPresetCSSVars(get().activePresetId, newTheme);
            applyAccent(get().accentColor);
            set({ theme: newTheme });
          }
        };

        mediaQuery.addEventListener('change', handleThemeChange);
        themeMediaQueryCleanup = () => mediaQuery.removeEventListener('change', handleThemeChange);
      },

      setMode: mode => {
        const newTheme = applyTheme(mode);
        const { activePresetId, accentColor, draftSettings } = get();
        const preset = THEME_PRESETS.find(p => p.id === activePresetId) ?? THEME_PRESETS[0];
        const isProTheme = Boolean(preset?.light || preset?.dark);
        const nextAccent =
          (isProTheme
            ? newTheme === 'dark'
              ? preset?.dark?.['--accent']
              : preset?.light?.['--accent']
            : preset?.accent) || accentColor;
        applyPresetCSSVars(activePresetId, newTheme);
        applyAccent(nextAccent);
        set({
          mode,
          theme: newTheme,
          accentColor: nextAccent,
          draftSettings: { ...draftSettings, accentColor: nextAccent },
        });
      },

      // تطبيق الثيم فعلياً مع جميع CSS variables
      setPreset: id => {
        const preset = THEME_PRESETS.find(p => p.id === id);
        if (!preset) return;

        // تطبيق الوضع (نهاري/ليلي): إن حدد الثيم defaultMode يُفعَّل عند اختياره،
        // وإلا يحافظ على الوضع الحالي للثيمات المزدوجة
        const isProTheme = !!(preset.light || preset.dark);
        const targetMode: ThemeMode = preset.defaultMode
          ? preset.defaultMode
          : isProTheme
            ? get().mode
            : preset.isDark
              ? 'dark'
              : 'light';

        const newTheme = applyTheme(targetMode);

        // تطبيق CSS variables
        applyPresetCSSVars(id, newTheme);

        // استخراج وتطبيق لون accent المناسب للوضع الحالي
        const resolvedAccent = isProTheme
          ? (newTheme === 'dark' ? preset.dark?.['--accent'] : preset.light?.['--accent']) ||
            preset.accent ||
            '#10b981'
          : preset.accent || '#10b981';

        applyAccent(resolvedAccent);

        const nextMode = targetMode;

        set({
          activePresetId: id,
          mode: nextMode,
          theme: newTheme,
          accentColor: resolvedAccent,
          draftSettings: { ...get().draftSettings, accentColor: resolvedAccent },
        });
      },

      setUiLayout: layout => {
        set({ uiLayout: layout });
      },

      setDraftAccentColor: color => {
        applyAccent(color);
        set(state => ({ draftSettings: { ...state.draftSettings, accentColor: color } }));
      },
      setDraftFont: font => {
        applyFont(font);
        set(state => ({ draftSettings: { ...state.draftSettings, font } }));
      },
      setDraftRadius: radius => {
        applyRadius(radius);
        set(state => ({ draftSettings: { ...state.draftSettings, radius } }));
      },
      setDraftFontSize: size => {
        applyFontSize(size);
        set(state => ({ draftSettings: { ...state.draftSettings, fontSize: size } }));
      },
      setDraftShadowStrength: strength => {
        applyShadowStrength(strength);
        set(state => ({ draftSettings: { ...state.draftSettings, shadowStrength: strength } }));
      },
      setDraftGlassBlur: blur => {
        applyGlassBlur(blur);
        set(state => ({ draftSettings: { ...state.draftSettings, glassBlur: blur } }));
      },
      setDraftGlassOpacity: opacity => {
        applyGlassOpacity(opacity);
        set(state => ({ draftSettings: { ...state.draftSettings, glassOpacity: opacity } }));
      },

      saveAppearanceSettings: () => {
        const { draftSettings } = get();
        set({
          accentColor: draftSettings.accentColor,
          font: draftSettings.font,
          radius: draftSettings.radius,
          fontSize: draftSettings.fontSize,
          shadowStrength: draftSettings.shadowStrength,
          glassBlur: draftSettings.glassBlur,
          glassOpacity: draftSettings.glassOpacity,
        });
      },

      revertAppearanceSettings: () => {
        const { accentColor, font, radius, fontSize, shadowStrength, glassBlur, glassOpacity } =
          get();
        applyAccent(accentColor);
        applyFont(font);
        applyRadius(radius);
        applyFontSize(fontSize);
        applyShadowStrength(shadowStrength);
        applyGlassBlur(glassBlur);
        applyGlassOpacity(glassOpacity);
        set({
          draftSettings: {
            accentColor,
            font,
            radius,
            fontSize,
            shadowStrength,
            glassBlur,
            glassOpacity,
          },
        });
      },

      toggleTheme: () => {
        const { theme, accentColor, activePresetId, draftSettings } = get();
        const newMode = theme === 'light' ? 'dark' : 'light';
        const newTheme = applyTheme(newMode);
        const preset = THEME_PRESETS.find(p => p.id === activePresetId);
        const isProTheme = Boolean(preset?.light || preset?.dark);
        const nextAccent =
          (isProTheme
            ? newTheme === 'dark'
              ? preset?.dark?.['--accent']
              : preset?.light?.['--accent']
            : preset?.accent) || accentColor;
        applyAccent(nextAccent);
        applyPresetCSSVars(activePresetId, newTheme);
        set({
          mode: newMode,
          theme: newTheme,
          accentColor: nextAccent,
          draftSettings: { ...draftSettings, accentColor: nextAccent },
        });
      },
    }),
    {
      name: 'al-zahra-appearance-storage',
      version: 6,
      migrate: (persistedState: unknown, version: number) => {
        const state = (persistedState ?? {}) as Record<string, unknown>;
        if (version < 2) {
          return {
            ...state,
            mode: 'light',
            activePresetId: 'espresso-cream-blue',
            accentColor: '#5c3a21',
            radius: 0.5,
          };
        }
        if (version < 6) {
          const mode = state.mode === 'dark' ? 'dark' : 'light';
          return {
            ...state,
            activePresetId: 'espresso-cream-blue',
            accentColor: mode === 'dark' ? '#facc15' : '#5c3a21',
          };
        }
        return state;
      },
      partialize: state => ({
        mode: state.mode,
        activePresetId: state.activePresetId,
        accentColor: state.accentColor,
        font: state.font,
        radius: state.radius,
        fontSize: state.fontSize,
        shadowStrength: state.shadowStrength,
        glassBlur: state.glassBlur,
        glassOpacity: state.glassOpacity,
        uiLayout: state.uiLayout,
      }),
      onRehydrateStorage: () => persistedState => {
        if (persistedState) {
          const theme = applyTheme(persistedState.mode);
          applyAccent(persistedState.accentColor);
          applyFont(persistedState.font);
          applyRadius(persistedState.radius);
          applyFontSize(persistedState.fontSize);
          applyShadowStrength(persistedState.shadowStrength);
          applyGlassBlur(persistedState.glassBlur);
          applyGlassOpacity(persistedState.glassOpacity);
          // تطبيق CSS variables الثيم المحفوظ عند تحميل الصفحة مع مراعاة الوضع
          applyPresetCSSVars(persistedState.activePresetId, theme);
        }
      },
    }
  )
);
