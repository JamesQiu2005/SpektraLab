// sidecar.ts — a frame's edits, in the macOS `Sidecar` JSON shape
// (`Model/Sidecar.swift`, schemaVersion 3).
//
// Where it lives is the core's business (`src-tauri/src/files.rs`:
// `<app data>/Sidecars/<file>-<sha256(path)[:16]>.spektra.json`). What is in
// it is this file's. Keys the port does not model (masks, the
// pair's fields) are carried through untouched, so opening a Mac sidecar here
// and saving it does not lose anything the Mac wrote.

import { type Adjustments, ADJUSTMENTS_DEFAULT, decodeAdjustments } from './adjustments.ts';
import { type Geometry, GEOMETRY_DEFAULT, decodeGeometry, encodeGeometry } from './geometry.ts';
import { type FilmParams, FILM_PARAMS_DEFAULT, decodeFilmParams } from './params.ts';

export type FrameState = 'unprocessed' | 'processed' | 'stale';
export type CameraExposurePreset = 'as_shot' | 'linear' | 'custom';

export interface DecodeSettings {
  whiteBalance: string;
  temperature: number;
  tint: number;
  lensCorrection: boolean;
}
export const DECODE_DEFAULT: DecodeSettings = {
  whiteBalance: 'As Shot',
  temperature: 5500,
  tint: 0,
  lensCorrection: false,
};

export interface Sidecar {
  schemaVersion: number;
  decoder: string;
  decode: DecodeSettings;
  params: FilmParams;
  adjustments: Adjustments;
  geometry: Geometry;
  /** Per photograph viewing choice; never a film parameter or clipboard group. */
  noFilm: boolean;
  /** The user's crop, restored when a film gate is switched off. */
  heldCrop?: Geometry | null;
  solvedEV?: number | null;
  /** Per-photo camera-preview reference. Derived data, never copied as film settings. */
  cameraExposureReference?: { ev: number; decodeKey: string };
  cameraExposurePreset?: CameraExposurePreset;
  placementNeedsFit: boolean;
  state: FrameState;
  /** Everything as read, for the keys the port carries but does not model. */
  raw: Record<string, unknown>;
}

export function newSidecar(): Sidecar {
  return {
    schemaVersion: 3,
    decoder: 'libraw',
    decode: DECODE_DEFAULT,
    params: FILM_PARAMS_DEFAULT,
    adjustments: ADJUSTMENTS_DEFAULT,
    geometry: GEOMETRY_DEFAULT,
    noFilm: false,
    solvedEV: null,
    placementNeedsFit: false,
    state: 'unprocessed',
    raw: {},
  };
}

/** Swift encodes a payload-less enum case as `{"processed": {}}`. */
function decodeState(v: unknown): FrameState {
  if (typeof v === 'string' && ['unprocessed', 'processed', 'stale'].includes(v)) return v as FrameState;
  if (v && typeof v === 'object') {
    const k = Object.keys(v)[0];
    if (k === 'processed' || k === 'stale' || k === 'unprocessed') return k;
  }
  return 'unprocessed';
}

export function decodeSidecar(raw: unknown): Sidecar {
  const o = raw && typeof raw === 'object' && !Array.isArray(raw) ? (raw as Record<string, unknown>) : {};
  const d = o.decode && typeof o.decode === 'object' ? (o.decode as Record<string, unknown>) : {};
  const reference = o.cameraExposureReference as Record<string, unknown> | null | undefined;
  let geometry = GEOMETRY_DEFAULT;
  if (o.geometry) geometry = decodeGeometry(o.geometry);
  else if (o.crop) geometry = decodeGeometry({ crop: o.crop });
  return {
    schemaVersion: 3,
    decoder: typeof o.decoder === 'string' ? o.decoder : 'coreimage',
    decode: {
      whiteBalance: typeof d.whiteBalance === 'string' ? d.whiteBalance : DECODE_DEFAULT.whiteBalance,
      temperature: typeof d.temperature === 'number' ? d.temperature : DECODE_DEFAULT.temperature,
      tint: typeof d.tint === 'number' ? d.tint : DECODE_DEFAULT.tint,
      lensCorrection: d.lensCorrection === true,
    },
    params: o.params ? decodeFilmParams(o.params) : FILM_PARAMS_DEFAULT,
    adjustments: o.adjustments ? decodeAdjustments(o.adjustments) : ADJUSTMENTS_DEFAULT,
    geometry,
    noFilm: o.noFilm === true,
    heldCrop: o.heldCrop ? decodeGeometry(o.heldCrop) : null,
    solvedEV: typeof o.solvedEV === 'number' ? o.solvedEV : null,
    cameraExposureReference: reference && typeof reference.ev === 'number' && Number.isFinite(reference.ev)
      && Math.abs(reference.ev) <= 6 && typeof reference.decodeKey === 'string'
      ? { ev: reference.ev, decodeKey: reference.decodeKey } : undefined,
    cameraExposurePreset: typeof o.cameraExposurePreset === 'string' && ['as_shot', 'linear', 'custom'].includes(o.cameraExposurePreset)
      ? o.cameraExposurePreset as CameraExposurePreset : undefined,
    placementNeedsFit: o.placementNeedsFit === true,
    state: decodeState(o.state),
    raw: o,
  };
}

/** Carry newer parameter keys without putting them on the engine wire.
 * Current modeled values always win, including false, null and whole arrays.
 * Optional fields omitted on purpose are cleared separately below. */
function preserveUnknown(raw: unknown, current: unknown): unknown {
  if (!current || typeof current !== 'object' || Array.isArray(current)) return current;
  const old = raw && typeof raw === 'object' && !Array.isArray(raw) ? raw as Record<string, unknown> : {};
  const out: Record<string, unknown> = { ...old, ...current };
  for (const [key, value] of Object.entries(current)) out[key] = preserveUnknown(old[key], value);
  return out;
}

function savedGeometry(raw: unknown, geometry: Geometry) {
  const out = preserveUnknown(raw, encodeGeometry(geometry)) as Record<string, unknown>;
  if (!geometry.intendedSize) delete out.intendedSize;
  if (geometry.lockedRatio == null) delete out.lockedRatio;
  return out;
}

export function encodeSidecar(s: Sidecar): Record<string, unknown> {
  const out: Record<string, unknown> = { ...s.raw };
  delete out.crop; // legacy key, superseded by geometry
  out.schemaVersion = 3;
  out.decoder = s.decoder;
  out.decode = preserveUnknown(s.raw.decode, s.decode);
  out.params = preserveUnknown(s.raw.params, s.params);
  out.adjustments = preserveUnknown(s.raw.adjustments, s.adjustments);
  out.geometry = savedGeometry(s.raw.geometry, s.geometry);
  if (s.noFilm) out.noFilm = true;
  else delete out.noFilm;
  if (s.heldCrop) out.heldCrop = savedGeometry(s.raw.heldCrop, s.heldCrop);
  else delete out.heldCrop;
  if (s.solvedEV != null) out.solvedEV = s.solvedEV;
  else delete out.solvedEV;
  if (s.cameraExposureReference) out.cameraExposureReference = s.cameraExposureReference;
  else delete out.cameraExposureReference;
  if (s.cameraExposurePreset) out.cameraExposurePreset = s.cameraExposurePreset;
  else delete out.cameraExposurePreset;
  if (s.placementNeedsFit) out.placementNeedsFit = true;
  else delete out.placementNeedsFit;
  out.state = { [s.state]: {} };
  // `source` is written by the core from the file itself.
  return out;
}
