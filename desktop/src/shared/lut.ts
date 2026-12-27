// Managed tables live in the app data store. Recipes carry only a reference.
export type LutRef = { id: string; name: string; on: boolean; intensity: number };
export type Cube = { size: number; values: number[] };
export const validId = (id: unknown): id is string => typeof id === 'string' && /^[a-f0-9]{64}$/.test(id);
export function validCube(raw: unknown): raw is Cube {
  const c = raw as Cube;
  return !!c && Number.isInteger(c.size) && c.size >= 2 && c.size <= 65 && Array.isArray(c.values) &&
    c.values.length === 3 * c.size ** 3 && c.values.every((v) => Number.isFinite(v) && Math.abs(v) <= 65504);
}
export function parseCube(text: string): Cube {
  const cube: Cube = { size: 0, values: [] };
  const invalid = new Error('Expected a 2–65 point 3D .cube with a 0–1 domain.');
  for (const line of text.split(/\r\n?|\n/)) {
    const row = line.split('#')[0]!.trim();
    if (!row || /^TITLE\s/.test(row)) continue;
    const [key, ...args] = row.split(/\s+/);
    if (key === 'LUT_3D_SIZE') {
      if (cube.size || args.length !== 1 || !/^\d+$/.test(args[0]!)) throw invalid;
      cube.size = Number(args[0]);
      if (cube.size < 2 || cube.size > 65) throw invalid;
    } else if (key === 'DOMAIN_MIN' || key === 'DOMAIN_MAX') {
      if (args.length !== 3 || args.some((x) => Number(x) !== (key === 'DOMAIN_MIN' ? 0 : 1))) throw invalid;
    } else {
      if (!cube.size || args.length !== 2 || cube.values.length >= 3 * cube.size ** 3) throw invalid;
      for (const x of [key!, ...args]) {
        if (!/^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?$/i.test(x)) throw invalid;
        cube.values.push(Math.fround(Number(x)));
      }
    }
  }
  if (!validCube(cube)) throw invalid;
  return cube;
}

const loaded = new Map<string, Cube>();
export function rememberCube(id: string, cube: Cube) {
  if (loaded.size >= 4) loaded.delete(loaded.keys().next().value!);
  loaded.set(id, cube);
}
export function activeCube(lut: LutRef | null): Cube | undefined {
  return lut?.on && lut.intensity > 0 ? loaded.get(lut.id) : undefined;
}

type RGB = [number, number, number];
export function sampleCube(c: RGB, cube: Cube, strength: number): RGB {
  const { size: n, values } = cube;
  const p = c.map((x) => Math.min(1, Math.max(0, x)) * (n - 1));
  const result = c.map((x, j) => x - strength * p[j]! / (n - 1)) as RGB;
  for (let corner = 0; corner < 8; corner++) {
    let weight = strength;
    let offset = 0;
    for (let j = 2; j >= 0; j--) {
      const lo = Math.floor(p[j]!);
      const f = p[j]! - lo;
      const high = (corner >> j) & 1;
      weight *= high ? f : 1 - f;
      offset = offset * n + Math.min(n - 1, lo + high);
    }
    for (let j = 0; j < 3; j++) result[j] = result[j]! + weight * values[3 * offset + j]!;
  }
  return result;
}
