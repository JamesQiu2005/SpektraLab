import { useEffect, useRef, useState } from 'react';
import { HUES, RGB } from '@shared/adjustments';
import { parseCube, rememberCube, validCube, validId, type LutRef } from '@shared/lut';
import { tz } from '../i18n';
import { ScrubSlider, signed } from '../controls/controls';
import { platform } from '../platform';
import { sessionStore, setAdjustments, shownAdjustments, useSession } from '../state/session';

const colors = ['#ef5757','#ef933c','#f3d153','#5cb968','#39cdcb','#568ced','#9754df','#e05cbb'];
export function ColorTools({ mixer }: { mixer: boolean }) {
  const a = useSession(shownAdjustments);
  const [h, setHue] = useState<typeof HUES[number]>('red');
  const [out, setOutput] = useState<typeof RGB[number]>('red');
  const labels = {
    red: tz('Red', '红'), orange: tz('Orange', '橙'), yellow: tz('Yellow', '黄'), green: tz('Green', '绿'),
    aqua: tz('Aqua', '青'), blue: tz('Blue', '蓝'), purple: tz('Purple', '紫'), magenta: tz('Magenta', '洋红'),
    hue: tz('Hue', '色相'), saturation: tz('Saturation', '饱和度'), luminance: tz('Luminance', '明度'),
  };
  const common = { range: [-100, 100] as [number, number], snap: 5, format: signed(0) };
  return <div className="v2-presets">
    <div className="row v2-bands">
      {mixer ? <>{tz('Output', '输出')}{RGB.map((c) => <button key={c} aria-pressed={out === c}
        className={'v2-chip' + (out === c ? ' on' : '')} onClick={() => setOutput(c)}>{labels[c]}</button>)}</> :
        HUES.map((c, i) => <button key={c} className="v2-hue" title={labels[c]} aria-label={labels[c]} aria-pressed={h === c}
          style={{ backgroundColor: colors[i] }} onClick={() => setHue(c)} />)}
    </div>
    {mixer ? RGB.map((k) => <ScrubSlider {...common} key={out + k} label={labels[k]} value={a.channelMixer[out][k]}
      onChange={(v) => setAdjustments((q) => ({ ...q, channelMixer: { ...q.channelMixer, [out]: { ...q.channelMixer[out], [k]: v } } }))} />) :
      (['hue', 'saturation', 'luminance'] as const).map((k) => <ScrubSlider {...common} key={h + k} label={labels[k]} value={a.hsl[h][k]}
        onChange={(v) => setAdjustments((q) => ({ ...q, hsl: { ...q.hsl, [h]: { ...q.hsl[h], [k]: v } } }))} />)}
  </div>;
}

type Entry = Pick<LutRef, 'id' | 'name'>;
const area = 'LUTs';
async function library(): Promise<Entry[]> {
  const list = await platform().storeRead(area, 'index.json') ?? [];
  if (!Array.isArray(list) || !list.every((e) => e && validId(e.id) && typeof e.name === 'string')) throw new Error('Invalid LUT index');
  return list;
}
export function LutPanel({ editable }: { editable: boolean }) {
  const ref = useSession((s) => shownAdjustments(s).lut);
  const input = useRef<HTMLInputElement>(null);
  const [entries, setEntries] = useState<Entry[]>([]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const missing = tz('Import the original .cube or disable this LUT.', '请导入原始 .cube 文件或关闭此 LUT。');
  useEffect(() => { void library().then(setEntries).catch(() => setError(missing)); }, [missing]);
  const set = (lut: LutRef | null) => setAdjustments((a) => ({ ...a, lut }), { step: true });
  async function select(item: Entry | File) {
    const selection = sessionStore.getState().selection;
    setBusy(true);
    setError('');
    try {
      let entry: Entry;
      if (item instanceof File) {
        if (item.size > 32 * 1024 * 1024 || !/\.cube$/i.test(item.name)) throw new Error();
        const cube = parseCube(await item.text());
        const digest = await crypto.subtle.digest('SHA-256', new Float32Array(cube.values));
        const id = Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
        entry = { id, name: item.name.slice(0, -5) };
        const list = [entry, ...(await library()).filter((e) => e.id !== id)];
        await platform().storeWrite(area, id + '.json', cube);
        await platform().storeWrite(area, 'index.json', list);
        rememberCube(id, cube);
        setEntries(list);
      } else {
        entry = item;
        const data = await platform().storeRead(area, entry.id + '.json');
        if (!validCube(data)) throw new Error();
        rememberCube(entry.id, data);
      }
      const s = sessionStore.getState();
      if (s.selection === selection && !s.batchExporting) set({ ...entry, on: true, intensity: 100 });
    } catch {
      setError(item instanceof File ? tz('Import failed. Use a 2–65 point 3D .cube, domain 0–1.', '导入失败，请使用 2–65 阶、范围 0–1 的 3D .cube。') : missing);
    } finally { setBusy(false); }
  }
  return <div className="v2-presets">
    <input type="file" ref={input} hidden accept=".cube" onChange={(e) => {
      const file = e.currentTarget.files?.[0];
      e.currentTarget.value = '';
      if (file) void select(file);
    }} />
    <div className="row">
      <select className="v2-stock-search" aria-label="3D LUT" disabled={!editable || busy} value={ref?.id ?? ''}
        onChange={(e) => {
          const entry = entries.find((x) => x.id === e.target.value);
          if (entry) void select(entry);
          else set(null);
        }}>
        <option value="">{tz('None', '无')}</option>
        {ref && !entries.some((e) => e.id === ref.id) && <option value={ref.id}>{ref.name} (?)</option>}
        {entries.map((e) => <option key={e.id} value={e.id}>{e.name}</option>)}
      </select>
      <button className="v2-chip" disabled={!editable || busy} onClick={() => input.current?.click()}>{tz('Import .cube', '导入 .cube')}</button>
    </div>
    {ref && <>
      <label className="v2-check-row"><input type="checkbox" checked={ref.on} disabled={!editable || busy}
        onChange={() => set({ ...ref, on: !ref.on })} />{tz('Apply LUT', '应用 LUT')}</label>
      <ScrubSlider label={tz('Intensity', '强度')} value={ref.intensity} range={[0,100]} zero={100} snap={5}
        format={(v) => v.toFixed(0) + '%'} disabled={!editable || busy || !ref.on}
        onChange={(v) => setAdjustments((a) => a.lut ? { ...a, lut: { ...a.lut, intensity: v } } : a)} />
    </>}
    {error && <span role="alert">{error}</span>}
  </div>;
}
