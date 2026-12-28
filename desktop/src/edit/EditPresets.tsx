import { useEffect, useState } from 'react';
import { ADJUSTMENTS_DEFAULT, decodeAdjustments, type Adjustments } from '@shared/adjustments';
import { platform } from '../platform';
import { CLIPBOARD_GROUPS, combinationSnapshot, type SettingsClip, type ClipboardGroup } from '@shared/clipboard';
import { decodeSidecar } from '@shared/sidecar';
import { tz } from '../i18n';
import { sessionStore, applySettingsClip, setAdjustments, shownAdjustments, useSession } from '../state/session';

// Windows keeps presets in the webview profile, separately from export recipes
// and per-picture edits. Only the checked groups replace the target's values.
const KEY = 'ui2.editPresets.v1';
const FIELDS = {
  light: ['exposure', 'brightness', 'contrast', 'highlights', 'shadows', 'whitePoint', 'blackPoint', 'vignette'],
  curve: ['curves'],
  colour: ['temperature', 'tint', 'saturation', 'colorBalance', 'vibrance', 'hsl', 'channelMixer'],
  lut: ['lut'],
} as const satisfies Record<string, readonly (keyof Adjustments)[]>;
type Group = keyof typeof FIELDS;
const GROUPS = Object.keys(FIELDS) as Group[];
type Preset = { favourite?: boolean; name: string; groups: Group[]; adjustments: Adjustments };

function replaceGroups(target: Adjustments, source: Adjustments, groups: Group[]): Adjustments {
  const result = { ...target };
  for (const group of groups) {
    for (const field of FIELDS[group]) Object.assign(result, { [field]: structuredClone(source[field]) });
  }
  return result;
}

// Never overwrite unreadable data or silently apply a subset of a newer preset.
function readPresets(): Preset[] | null {
  try {
    const data: unknown = JSON.parse(localStorage.getItem(KEY) ?? '[]');
    if (!Array.isArray(data)) return null;
    const entries = data as Preset[];
    if (!entries.every((p) => p && typeof p.name === 'string' && p.name.trim() &&
      Array.isArray(p.groups) && p.groups.length && p.groups.every((g) => GROUPS.includes(g)) &&
      p.adjustments && typeof p.adjustments === 'object' &&
      p.groups.every((g) => FIELDS[g].every((field) => Object.hasOwn(p.adjustments, field) || ['vibrance', 'channelMixer', 'hsl'].includes(field))))) return null;
    return entries;
  } catch { return null; }
}

export function EditPresets({ editable }: { editable: boolean }) {
  const current = useSession(shownAdjustments);
  const [items, setItems] = useState(readPresets);
  const [name, setName] = useState('');
  const [groups, setGroups] = useState<Group[]>(['light', 'curve', 'colour']);
  const [removing, setRemoving] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    const sync = (event: StorageEvent) => {
      if (event.key === KEY || event.key === null) { setItems(readPresets()); setRemoving(null); }
    };
    window.addEventListener('storage', sync);
    return () => window.removeEventListener('storage', sync);
  }, []);
  const labels = { light: tz('Light', '光线'), curve: tz('Curve', '曲线'), colour: tz('Colour', '颜色'), lut: 'LUT' };
  const duplicate = (list: Preset[]) => list.some((p) => p.name.toLowerCase() === name.trim().toLowerCase());
  const [managing, setManaging] = useState('');
  const [rename, setRename] = useState('');
  const [deleted, setDeleted] = useState<Preset | null>(null);
  function change(update: (list: Preset[]) => Preset[]) {
    const list = readPresets();
    if (!list) { setItems(null); return false; }
    const updated = update(list);
    if (new Set(updated.map((p) => p.name.toLowerCase())).size !== updated.length) return false;
    try {
      localStorage.setItem(KEY, JSON.stringify(updated));
      setItems(updated);
      setManaging('');
      setRemoving(null);
      setFailed(false);
      return true;
    } catch { setFailed(true); return false; }
  }
  function save() {
    const preset = { name: name.trim(), groups, adjustments: replaceGroups(ADJUSTMENTS_DEFAULT, current, groups) };
    if (change((list) => [preset, ...list])) setName('');
  }
  function modify(preset: Preset, patch: Partial<Preset>) {
    change((list) => list.map((p) => p.name === preset.name ? { ...p, ...patch } : p));
  }
  if (!items) return <p role="alert">{tz('Presets could not be read. The saved data is unchanged.', '无法读取预设，原数据已保留。')}</p>;
  return (
    <div className="v2-presets">
      <div className="row">
        {GROUPS.map((g) => <button key={g} aria-pressed={groups.includes(g)}
          className={'v2-chip' + (groups.includes(g) ? ' on' : '')}
          onClick={() => setGroups(groups.includes(g) ? groups.filter((x) => x !== g) : [...groups, g])}>{labels[g]}</button>)}
      </div>
      <form className="row" onSubmit={(e) => { e.preventDefault(); if (editable && groups.length && name.trim() && !duplicate(items)) save(); }}>
        <input className="v2-stock-search" maxLength={80} value={name} onChange={(e) => setName(e.target.value)}
          aria-label={tz('Preset name', '预设名称')} placeholder={tz('Preset name', '预设名称')} />
        <button type="submit" className="v2-chip" disabled={!editable || !groups.length || !name.trim() || duplicate(items)}>{tz('Save', '保存')}</button>
      </form>
      {duplicate(items) && <span role="status">{tz('Choose a different name.', '该名称已存在，请换一个名称。')}</span>}
      {failed && <span role="alert">{tz('Could not save presets.', '无法保存预设。')}</span>}
      {deleted && <button className="v2-chip" disabled={items.some((p) => p.name.toLowerCase() === deleted.name.toLowerCase())}
        onClick={() => { if (change((list) => [deleted, ...list])) setDeleted(null); }}>{tz('Undo delete', '撤销删除')}</button>}
      {[...items].sort((a, b) => Number(!!b.favourite) - Number(!!a.favourite)).map((preset) => (
        <div className="row" key={preset.name}>
          <button className="v2-preset" disabled={!editable} title={preset.name}
            onClick={() => setAdjustments((a) => replaceGroups(a, decodeAdjustments(preset.adjustments), preset.groups), { step: true })}>
            <span>{preset.name}</span>
            <small>{preset.groups.map((g) => labels[g]).join(' · ')}</small>
          </button>
          <button className="v2-chip" aria-label={tz('Favourite', '收藏') + ' ' + preset.name} aria-pressed={!!preset.favourite}
            onClick={() => modify(preset, { favourite: !preset.favourite })}>{preset.favourite ? '★' : '☆'}</button>
          <button className="v2-chip" aria-label={tz('Manage', '管理') + ' ' + preset.name}
            onClick={() => { setManaging(managing === preset.name ? '' : preset.name); setRename(preset.name); }}>…</button>
          {managing === preset.name && <div className="row" style={{ flexBasis: '100%' }}>
            <input className="v2-stock-search" aria-label={tz('New name', '新名称')} maxLength={80} value={rename} onChange={(e) => setRename(e.target.value)} />
            <button className="v2-chip" disabled={!rename.trim() || items.some((p) => p !== preset && p.name.toLowerCase() === rename.trim().toLowerCase())}
              onClick={() => modify(preset, { name: rename.trim() })}>{tz('Rename', '重命名')}</button>
            <button className="v2-chip" disabled={!editable} onClick={async () => {
              if (await platform().confirm(tz('Update preset', '更新预设'), tz('Replace the saved groups with the current settings?', '用当前设置替换预设中保存的各组？')))
                modify(preset, { adjustments: replaceGroups(ADJUSTMENTS_DEFAULT, current, preset.groups) });
            }}>{tz('Update', '更新')}</button>
          </div>}
          {removing === preset.name ? <>
            <button className="v2-chip" onClick={() => { if (change((list) => list.filter((p) => p.name !== preset.name))) setDeleted(preset); }}>{tz('Delete', '删除')}</button>
            <button className="v2-chip" onClick={() => setRemoving(null)}>{tz('Cancel', '取消')}</button>
          </> : <button className="v2-chip" aria-label={tz('Delete preset', '删除预设') + ' ' + preset.name}
            onClick={() => setRemoving(preset.name)}>×</button>}
        </div>
      ))}
    </div>
  );
}

export const GROUP_WORDS: Record<ClipboardGroup, () => string> = {
  adjustments: () => tz('Edit adjustments', '编辑调整'),
  filmAndPaper: () => tz('Film & Paper', '胶片与相纸'),
  exposure: () => tz('Exposure', '曝光'),
  whiteBalance: () => tz('White Balance', '白平衡'),
  filmEffects: () => tz('Format · Grain · Halation', '画幅 · 颗粒 · 光晕'),
  printEffects: () => tz('Enlarger · Effects', '放大机 · 效果'),
  scenePlacement: () => tz('Scene Placement', '场景定位'),
};

const COMBINATIONS = 'ui2.combinations.v1';
function readCombinations(): SettingsClip[] | null {
  try {
    const entries = JSON.parse(localStorage.getItem(COMBINATIONS) ?? '[]') as SettingsClip[];
    if (!Array.isArray(entries) || !entries.every((c) => typeof c.sourceName === 'string' && c.sourceName.trim() &&
      Array.isArray(c.groups) && c.groups.length && c.groups.every((g) => CLIPBOARD_GROUPS.includes(g)) &&
      c.settings && typeof c.settings === 'object')) return null;
    return entries.map((c) => ({ ...c, settings: decodeSidecar(c.settings) }));
  } catch { return null; }
}

export function Combinations({ editable }: { editable: boolean }) {
  const [list, setList] = useState(readCombinations);
  const [name, setName] = useState('');
  const [groups, setGroups] = useState<ClipboardGroup[]>(['filmAndPaper', 'filmEffects', 'printEffects', 'adjustments']);
  const [failed, setFailed] = useState(false);
  const [removing, setRemoving] = useState('');
  const placement = useSession((s) => s.gate.sceneLatitude);
  const batch = useSession((s) => s.picked.length);
  const duplicate = (items: SettingsClip[]) => items.some((i) => i.sourceName.toLowerCase() === name.trim().toLowerCase());
  function save(remove?: string) {
    const prev = readCombinations();
    if (!prev || (!remove && duplicate(prev))) { setList(prev); return; }
    const next = remove ? prev.filter((c) => c.sourceName !== remove) :
      [{ sourceName: name.trim(), groups, settings: sessionStore.getState().sidecar }, ...prev];
    try {
      localStorage.setItem(COMBINATIONS, JSON.stringify(next.map(combinationSnapshot)));
      setList(readCombinations());
      if (!remove) setName('');
      setRemoving('');
      setFailed(false);
    } catch { setFailed(true); }
  }
  if (!list) return <p role="alert">{tz('Cannot read combinations. Saved data unchanged.', '无法读取组合，已保留原数据。')}</p>;
  return <div className="v2-presets">
    <div className="row">
      {CLIPBOARD_GROUPS.filter((g) => g !== 'scenePlacement' || placement).map((g) =>
        <button key={g} className={'v2-chip' + (groups.includes(g) ? ' on' : '')} aria-pressed={groups.includes(g)}
          onClick={() => setGroups(groups.includes(g) ? groups.filter((k) => g !== k) : [...groups, g])}>{GROUP_WORDS[g]()}</button>)}
    </div>
    <div className="row">
      <input aria-label={tz('Combination name', '组合名称')} className="v2-stock-search" maxLength={80}
        placeholder={tz('Combination name', '组合名称')} value={name} onChange={(e) => setName(e.target.value)} />
      <button className="v2-chip" disabled={!editable || !name.trim() || !groups.length || duplicate(list)}
        onClick={() => save()}>{tz('Save', '保存')}</button>
    </div>
    {failed && <span role="alert">{tz('Could not save combinations.', '无法保存组合。')}</span>}
    {list.map((clip) => <div className="row" key={clip.sourceName}>
      <button className="v2-preset" disabled={!editable || (!placement && clip.groups.includes('scenePlacement'))}
        onClick={async () => {
          if (batch > 1 && !await platform().confirm(tz('Apply combination', '应用组合'),
            tz(`Apply to ${batch} frames? Only the active frame supports Undo.`, `应用到 ${batch} 张？仅当前照片可以撤销。`))) return;
          await applySettingsClip(clip);
        }}>
        <span>{clip.sourceName}</span>
        <small>{clip.groups.map((g) => GROUP_WORDS[g]()).join(' · ')}</small>
      </button>
      {removing === clip.sourceName ? <>
        <button className="v2-chip" onClick={() => save(clip.sourceName)}>{tz('Delete', '删除')}</button>
        <button className="v2-chip" onClick={() => setRemoving('')}>{tz('Cancel', '取消')}</button>
      </> : <button className="v2-chip" aria-label={tz('Delete combination', '删除组合') + ' ' + clip.sourceName}
        onClick={() => setRemoving(clip.sourceName)}>×</button>}
    </div>)}
  </div>;
}
