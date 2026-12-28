// settings.ts — the app's own preferences (the macOS `UserDefaults` `ui2.*`).
//
// Per-viewer conveniences live in the webview's localStorage, which Tauri
// keeps in the app's data directory. The store takes its `Storage` as an
// argument (AGENTS.md trap 24): tests inject a throwaway one and never read
// the shared store.

import { createStore, type StoreApi } from 'zustand/vanilla';
import { useStore } from 'zustand';
import type { LanguageSetting } from '../i18n';
import type { SideUnit } from '@shared/params';
import type { PreviewGamut } from '../canvas/colorSpace';
import { RENDER_PREFERENCES_DEFAULT, renderPreferences } from '@shared/renderPreferences';
import { NEW_PHOTO_DEFAULTS, type NewPhotoDefaults } from '@shared/newPhotoDefaults';

export type InterfaceScale = 100 | 115 | 130;
export const INTERFACE_SCALES: InterfaceScale[] = [100, 115, 130];
export const PREVIEW_EDGES = [3840, 2560, 1920, 1080] as const;
export type PreviewLongEdge = 'auto' | (typeof PREVIEW_EDGES)[number];

export function resolvePreviewLongEdge(preference: PreviewLongEdge, softwareVulkan: boolean): number {
  return preference === 'auto' ? (softwareVulkan ? 1080 : 2560) : preference;
}
// Declared before loadSettings runs for the module's own store below: a
// reference to a const not yet initialised throws, and loadSettings's catch
// would then hand every setting back at its default.
export const RECENT_FOLDERS_MAX = 8;
export const PANEL_WIDTHS = { leftWidth: [232, 254, 380], rightWidth: [280, 288, 364] } as const;
export function boundedPanelWidth(key: keyof typeof PANEL_WIDTHS, width: number): number {
  const [lo, normal, hi] = PANEL_WIDTHS[key];
  return Number.isFinite(width) ? Math.max(lo, Math.min(hi, width)) : normal;
}

/** v2 rails: 280–440 epx, 320 by default (README §1.1). */
export function boundedRail(width: number): number {
  return Number.isFinite(width) ? Math.max(280, Math.min(440, Math.round(width))) : 320;
}
/** The browser's width (PRD-W5 R4; the Mac's `MacMetric.browserRange` and default). */
export function boundedBrowser(width: number): number {
  return Number.isFinite(width) ? Math.max(240, Math.min(900, Math.round(width))) : 430;
}

export interface Settings extends NewPhotoDefaults {
  language: LanguageSetting;
  interfaceScale: InterfaceScale;
  previewLongEdge: PreviewLongEdge;
  previewGamut: PreviewGamut;
  sideUnit: SideUnit;
  decoupleEffects: boolean;
  recalculateEffectsAfterCrop: boolean;
  diBlueCompensation: boolean;
  parametersTab: 'preDev' | 'postDev';
  /** v2: the left column hidden by hand (the column toggle, F7, Ctrl+B). */
  leftCollapsed: boolean;
  /** v2: the split off — the browser hidden, the picture has the window (the split toggle, F8). */
  rightCollapsed: boolean;
  filmstripCollapsed: boolean;
  leftWidth: number;
  rightWidth: number;
  filmEdgeBodySeed: number;
  collapsedSections: Record<string, boolean>;
  /** v2: the Library grid's tile size in epx (the toolbar's slider, PC-L1: 147 by default, six to a row). */
  libraryTile: number;
  lastFolder: string | null;
  libraryDirectory: string | null;
  advanceAfterRating: boolean;
  folderRawOnly: boolean;
  /** Folders opened most recently, newest first (File › Open Recent). */
  recentFolders: string[];
  settingsPage: 'general' | 'rendering' | 'memory' | 'diagnostics' | 'agents';
  /** v2: the left column's width (README §1.1: 320, dragged 280–440, double-click resets). */
  railLeft: number;
  railRight: number;
  /** v2: the browser's width (PRD-W5 R4: 430, dragged 240–900, kept across launches). */
  browserWidth: number;
  /** v2: View › Navigator. */
  navigatorHidden: boolean;
  /** v2: Settings' chosen pane. */
  settingsPane: 'general' | 'recipes' | 'library' | 'rendering' | 'engine' | 'diagnostics';
  /** v2: the Copy Settings groups last used (Ctrl+Shift+C copies with them). */
  copyGroups: string[];
}

export const SETTINGS_DEFAULT: Settings = {
  ...NEW_PHOTO_DEFAULTS,
  language: 'system',
  interfaceScale: 115,
  previewLongEdge: 'auto',
  previewGamut: 'auto',
  sideUnit: 'mm',
  decoupleEffects: false,
  ...RENDER_PREFERENCES_DEFAULT,
  parametersTab: 'preDev',
  leftCollapsed: false,
  rightCollapsed: false,
  filmstripCollapsed: false,
  leftWidth: 254,
  rightWidth: 288,
  filmEdgeBodySeed: 0,
  collapsedSections: {},
  libraryTile: 147,
  lastFolder: null,
  libraryDirectory: null,
  advanceAfterRating: false,
  folderRawOnly: false,
  recentFolders: [],
  settingsPage: 'general',
  railLeft: 320,
  railRight: 320,
  browserWidth: 430,
  navigatorHidden: false,
  settingsPane: 'general',
  copyGroups: [],
};

const KEY = 'ui2.settings';

export function loadSettings(storage: Pick<Storage, 'getItem'> | null): Settings {
  try {
    const raw = storage?.getItem(KEY);
    if (!raw) return SETTINGS_DEFAULT;
    const o = JSON.parse(raw) as Partial<Settings>;
    const out = { ...SETTINGS_DEFAULT } as Record<string, unknown>;
    for (const k of Object.keys(SETTINGS_DEFAULT) as (keyof Settings)[]) {
      const v = o[k];
      const d = SETTINGS_DEFAULT[k];
      if (v !== undefined && (typeof v === typeof d || d === null)) out[k] = v;
    }
    const s = out as unknown as Settings;
    if (!INTERFACE_SCALES.includes(s.interfaceScale)) s.interfaceScale = SETTINGS_DEFAULT.interfaceScale;
    if (typeof s.libraryDirectory !== 'string' || !s.libraryDirectory.trim()) s.libraryDirectory = null;
    const preview = o.previewLongEdge;
    s.previewLongEdge = typeof preview === 'number' && PREVIEW_EDGES.includes(preview)
      ? preview : 'auto';
    if (!(['auto', 'srgb', 'display-p3'] as const).includes(s.previewGamut)) s.previewGamut = SETTINGS_DEFAULT.previewGamut;
    s.leftWidth = boundedPanelWidth('leftWidth', s.leftWidth);
    s.rightWidth = boundedPanelWidth('rightWidth', s.rightWidth);
    s.railLeft = boundedRail(s.railLeft);
    s.railRight = boundedRail(s.railRight);
    s.browserWidth = boundedBrowser(s.browserWidth);
    if (!['general', 'recipes', 'library', 'rendering', 'engine', 'diagnostics'].includes(s.settingsPane)) s.settingsPane = 'general';
    s.copyGroups = (Array.isArray(s.copyGroups) ? s.copyGroups : []).filter((g): g is string => typeof g === 'string');
    if (!Number.isInteger(s.filmEdgeBodySeed) || s.filmEdgeBodySeed < 0 || s.filmEdgeBodySeed > 2147483647) s.filmEdgeBodySeed = 0;
    if (!['general', 'rendering', 'memory', 'diagnostics', 'agents'].includes(s.settingsPage)) s.settingsPage = 'general';
    s.recentFolders = (Array.isArray(s.recentFolders) ? s.recentFolders : [])
      .filter((p): p is string => typeof p === 'string' && p.length > 0).slice(0, RECENT_FOLDERS_MAX);
    return s;
  } catch {
    return SETTINGS_DEFAULT;
  }
}

export interface SettingsStore extends Settings {
  set<K extends keyof Settings>(key: K, value: Settings[K]): void;
  toggleSection(key: string): void;
}

export function createSettingsStore(storage: Pick<Storage, 'getItem' | 'setItem'> | null): StoreApi<SettingsStore> {
  return createStore<SettingsStore>((set, get) => ({
    ...loadSettings(storage),
    set(key, value) {
      if (key === 'railLeft' || key === 'railRight') value = boundedRail(value as number) as Settings[typeof key];
      if (key === 'browserWidth') value = boundedBrowser(value as number) as Settings[typeof key];
      if (key === 'leftWidth' || key === 'rightWidth') value = boundedPanelWidth(key, value as number) as Settings[typeof key];
      set({ [key]: value } as Partial<SettingsStore>);
      persist(get());
    },
    toggleSection(key) {
      const c = { ...get().collapsedSections };
      c[key] = !c[key];
      set({ collapsedSections: c });
      persist(get());
    },
  }));
  function persist(s: SettingsStore) {
    queueMicrotask(() => {
      try {
        const out: Record<string, unknown> = {};
        for (const k of Object.keys(SETTINGS_DEFAULT)) out[k] = (s as unknown as Record<string, unknown>)[k];
        storage?.setItem(KEY, JSON.stringify(out));
      } catch {
        /* private window, blocked storage: the setting lasts the session */
      }
    });
  }
}

function defaultStorage(): Storage | null {
  try {
    return typeof window !== 'undefined' ? window.localStorage : null;
  } catch {
    return null;
  }
}

export const settingsStore = createSettingsStore(defaultStorage());


/** One folder, one entry: slashes and a trailing separator do not make a
 * second one, nor does letter case on a Windows path. */
function sameFolder(a: string, b: string): boolean {
  const key = (p: string) => {
    const n = p.replace(/\\/g, '/').replace(/\/+$/, '');
    return /^([a-z]:|\/\/)/i.test(n) ? n.toLowerCase() : n;
  };
  return key(a) === key(b);
}

/** `recent` with `dir` in front, once, and no more than RECENT_FOLDERS_MAX. */
export function withRecentFolder(recent: readonly string[], dir: string): string[] {
  return [dir, ...recent.filter((p) => !sameFolder(p, dir))].slice(0, RECENT_FOLDERS_MAX);
}

export function rememberFolder(dir: string) {
  const s = settingsStore.getState();
  const next = withRecentFolder(s.recentFolders, dir);
  // Opening the folder already in front again changes nothing, and so
  // nothing downstream (the native menu) needs to hear about it.
  if (next.length === s.recentFolders.length && next.every((p, i) => p === s.recentFolders[i])) return;
  s.set('recentFolders', next);
}

export function forgetRecentFolders() {
  settingsStore.getState().set('recentFolders', []);
}

/** One folder leaves the list (it is no longer there). */
export function forgetRecentFolder(dir: string) {
  const s = settingsStore.getState();
  if (s.recentFolders.some((p) => sameFolder(p, dir))) s.set('recentFolders', s.recentFolders.filter((p) => !sameFolder(p, dir)));
}
// The headless CLI has no WebView localStorage. Mirror only the two switches
// that affect pixels, via an atomic native write independent of batch leases.
// Serialize writes so a slow startup save cannot replace a newer selection.
let renderingSave: Promise<void> = Promise.resolve();
export function syncAgentRenderingPreferences(): Promise<void> {
  if (typeof window === 'undefined' || !('__TAURI_INTERNALS__' in window)) return Promise.resolve();
  const preferences = renderPreferences(settingsStore.getState());
  renderingSave = renderingSave.catch(() => undefined).then(async () => {
    const { invoke } = await import('@tauri-apps/api/core');
    await invoke('agent_rendering_set', { preferences });
  });
  return renderingSave;
}
function mirrorRenderingPreferences() {
  void syncAgentRenderingPreferences().catch(async (error: unknown) => {
    console.error('Could not save shared rendering preferences:', error);
    const { message } = await import('@tauri-apps/plugin-dialog');
    await message(`Could not save rendering preferences for command-line tools. Retry changing the setting before using agent export.\n${String(error)}`,
      { title: 'SpektraLab', kind: 'error' }).catch((dialogError: unknown) => console.error(dialogError));
  });
}
mirrorRenderingPreferences();
settingsStore.subscribe((next, previous) => {
  if (next.recalculateEffectsAfterCrop !== previous.recalculateEffectsAfterCrop || next.diBlueCompensation !== previous.diBlueCompensation)
    mirrorRenderingPreferences();
});
export function useSettings<T>(sel: (s: SettingsStore) => T): T {
  return useStore(settingsStore, sel);
}
