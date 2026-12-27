import { useEffect, useState } from 'react';
import { ADJUSTMENTS_DEFAULT, decodeAdjustments, type Adjustments } from '@shared/adjustments';
import { tz } from '../i18n';
import { setAdjustments, shownAdjustments, useSession } from '../state/session';

// Windows keeps presets in the webview profile, separately from export recipes
// and per-picture edits. Only the checked groups replace the target's values.
const KEY = 'ui2.editPresets.v1';
const FIELDS = {
  light: ['exposure', 'brightness', 'contrast', 'highlights', 'shadows', 'whitePoint', 'blackPoint', 'vignette'],
  curve: ['curves'],
  colour: ['temperature', 'tint', 'saturation', 'colorBalance'],
} as const satisfies Record<string, readonly (keyof Adjustments)[]>;
type Group = keyof typeof FIELDS;
const GROUPS = Object.keys(FIELDS) as Group[];
type Preset = { name: string; groups: Group[]; adjustments: Adjustments };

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
      p.groups.every((g) => FIELDS[g].every((field) => Object.hasOwn(p.adjustments, field))))) return null;
    return entries;
  } catch { return null; }
}

export function EditPresets({ editable }: { editable: boolean }) {
  const current = useSession(shownAdjustments);
  const [items, setItems] = useState(readPresets);
  const [name, setName] = useState('');
  const [groups, setGroups] = useState<Group[]>(GROUPS);
  const [removing, setRemoving] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    const sync = (event: StorageEvent) => {
      if (event.key === KEY || event.key === null) { setItems(readPresets()); setRemoving(null); }
    };
    window.addEventListener('storage', sync);
    return () => window.removeEventListener('storage', sync);
  }, []);
  const labels = { light: tz('Light', '光线'), curve: tz('Curve', '曲线'), colour: tz('Colour', '颜色') };
  const duplicate = (list: Preset[]) => list.some((p) => p.name.toLowerCase() === name.trim().toLowerCase());
  function save(remove?: string) {
    const list = readPresets();
    if (!list || (!remove && duplicate(list))) { setItems(list); return; }
    const updated = remove ? list.filter((p) => p.name !== remove) : [
      { name: name.trim(), groups, adjustments: replaceGroups(ADJUSTMENTS_DEFAULT, current, groups) }, ...list,
    ];
    try {
      localStorage.setItem(KEY, JSON.stringify(updated));
      setItems(updated);
      if (!remove) setName('');
      setRemoving(null);
      setFailed(false);
    } catch { setFailed(true); }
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
      {items.map((preset) => (
        <div className="row" key={preset.name}>
          <button className="v2-preset" disabled={!editable} title={preset.name}
            onClick={() => setAdjustments((a) => replaceGroups(a, decodeAdjustments(preset.adjustments), preset.groups), { step: true })}>
            <span>{preset.name}</span>
            <small>{preset.groups.map((g) => labels[g]).join(' · ')}</small>
          </button>
          {removing === preset.name ? <>
            <button className="v2-chip" onClick={() => save(preset.name)}>{tz('Delete', '删除')}</button>
            <button className="v2-chip" onClick={() => setRemoving(null)}>{tz('Cancel', '取消')}</button>
          </> : <button className="v2-chip" aria-label={tz('Delete preset', '删除预设') + ' ' + preset.name}
            onClick={() => setRemoving(preset.name)}>×</button>}
        </div>
      ))}
    </div>
  );
}
