// LayoutCanvas.tsx — the main canvas showing the multi-photo layout (shared/layouts.ts) instead of one
// photograph. Every cell shows its photograph as last developed in this session; clicking a cell opens that
// photograph for editing, so the rails edit it and its cell follows each print as it lands. "Single photo"
// goes back to the one-photograph canvas, "Edit layout…" to LayoutPage. Cells are placed with the export's own
// `coverPlacement`, as LayoutPage's preview places them.
//
// What a cell shows: the print of a photograph developed in this session (film, paper, exposure: Layer 1),
// kept here at 1600 px, else its filmstrip picture (its last print, or the file's embedded preview). Layer 2
// (crop, tone curves) is drawn by the GL canvas only, so it shows in Single photo and in the export, not here.

import { useEffect, useRef, useState } from 'react';
import { tz } from '../i18n';
import { type CellPhoto, cellRects, coverPlacement, sheetSize, templateOf } from '@shared/layouts';
import { click, sessionStore, setPages, showLayout, useSession } from '../state/session';
import { frameImages, rgbaToURL } from '../state/frames';
import { thumbs } from '../state/thumbs';

/** Each photograph's latest print at a size that fills a large cell, by path (blob URLs). */
const prints = new Map<string, string>();
const PRINT_EDGE = 1600;

const baseName = (p: string) => p.split(/[\\/]/).pop() ?? p;

function Cell({ photo, w, h, url }: { photo: CellPhoto; w: number; h: number; url: string | null }) {
  const [natural, setNatural] = useState<{ w: number; h: number } | null>(null);
  if (!url) return <div className="layout-empty">{baseName(photo.path)}</div>;
  const p = natural ? coverPlacement(natural.w, natural.h, w, h, photo) : null;
  return (
    <img
      src={url}
      alt=""
      draggable={false}
      onLoad={(e) => setNatural({ w: e.currentTarget.naturalWidth, h: e.currentTarget.naturalHeight })}
      style={p ? { position: 'absolute', left: p.ox, top: p.oy, width: p.w, height: p.h } : { width: '100%', height: '100%', objectFit: 'cover' }}
    />
  );
}

export function LayoutCanvas() {
  const doc = useSession((s) => s.layoutDoc);
  const selection = useSession((s) => s.selection);
  const imageVersion = useSession((s) => s.imageVersion);
  useSession((s) => s.thumbVersion);
  const [printVersion, setPrintVersion] = useState(0);
  const area = useRef<HTMLDivElement>(null);
  const [box, setBox] = useState({ w: 800, h: 600 });
  const converting = useRef(false);
  const again = useRef(false);

  useEffect(() => {
    const el = area.current;
    if (!el) return;
    const ro = new ResizeObserver(() => setBox({ w: el.clientWidth - 32, h: el.clientHeight - 32 }));
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  // The selected photograph's print, each time one lands. A slider drag lands many: one conversion at a time,
  // then the newest print once more.
  useEffect(() => {
    const convert = async () => {
      if (converting.current) {
        again.current = true;
        return;
      }
      converting.current = true;
      try {
        do {
          again.current = false;
          // Read now, not from the render that started this: a later pass may be for another photograph.
          const path = sessionStore.getState().selection;
          const print = frameImages.print;
          if (!path || !print) break;
          const url = await rgbaToURL(print, PRINT_EDGE);
          if (!url) break;
          // Another photograph was opened while converting: this print is not its.
          if (sessionStore.getState().selection !== path || frameImages.print !== print) {
            URL.revokeObjectURL(url);
            again.current = true;
            continue;
          }
          const old = prints.get(path);
          if (old) URL.revokeObjectURL(old);
          prints.set(path, url);
          setPrintVersion((v) => v + 1);
        } while (again.current);
      } finally {
        converting.current = false;
      }
    };
    void convert();
  }, [imageVersion, selection]);

  const t = templateOf(doc.template);
  const cells = t.cells.map((_, i) => doc.cells[i] ?? null);
  const sheet = sheetSize(doc, 1000);
  const k = Math.max(0.01, Math.min(box.w / sheet.width, box.h / sheet.height));
  const pw = Math.max(1, Math.round(sheet.width * k)), ph = Math.max(1, Math.round(sheet.height * k));
  const rects = cellRects(doc, pw, ph);
  const grey = Math.round(doc.tone * 255);
  void printVersion;

  return (
    <div className="canvas-wrap layout-canvas" ref={area} data-testid="layout-canvas">
      <div className="layout-canvas-bar">
        <button className="btn" onClick={() => showLayout(false)} data-testid="layout-single">
          {tz('Single photo', '单张照片')}
        </button>
        <button className="btn" onClick={() => setPages({ layoutOpen: true })}>
          {tz('Edit layout…', '编辑排版…')}
        </button>
      </div>
      <div className="layout-sheet" style={{ width: pw, height: ph, background: `rgb(${grey},${grey},${grey})` }}>
        {rects.map((r, i) => {
          const photo = cells[i] ?? null;
          const url = photo ? (prints.get(photo.path) ?? thumbs.get(photo.path)) : null;
          return (
            <div
              key={i}
              className={'layout-cell' + (photo && photo.path === selection ? ' on' : '')}
              style={{ left: r.x, top: r.y, width: r.w, height: r.h }}
              onClick={() => photo && photo.path !== selection && click(photo.path)}
              title={photo ? baseName(photo.path) : undefined}
              data-testid={'layout-canvas-cell-' + i}
            >
              {photo ? <Cell photo={photo} w={r.w} h={r.h} url={url} /> : <div className="layout-empty">{tz('Empty', '空')}</div>}
            </div>
          );
        })}
      </div>
    </div>
  );
}
