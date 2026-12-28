import { describe, expect, it } from 'vitest';
import {
  ADJUSTMENTS_DEFAULT,
  CURVE_IDENTITY,
  SRGB_MID_GREY,
  applyLayer2,
  decodeAdjustments,
  evaluateCurve,
  insertPoint,
  isNeutral,
  swapWheelColors,
  tonePosition,
} from './adjustments';

describe('layer 2', () => {
  it('grades eight hue bands and mixer offsets, preserving neutral greys', () => {
    function grade(a: unknown, rgb = [0.6, 0.2, 0.2]) {
      const data = new Float32Array([...rgb, 1]);
      applyLayer2(data, 1, 1, decodeAdjustments(a), SRGB_MID_GREY);
      return [...data].slice(0, 3);
    }
    const red = { hsl: { red: { saturation: -100 } } };
    expect(grade(red)[0]).toBeCloseTo(.28504);
    expect(grade(red)[1]).toBeCloseTo(.28504);
    expect(grade(red, [.5,.5,.5])).toEqual([.5,.5,.5]);
    expect(grade({ vibrance: 100 })[0]).toBeGreaterThan(.69);
    expect(grade({ channelMixer: { red: { red: -100, blue: 100 } } })[0]).toBeCloseTo(.2);
    expect(isNeutral(decodeAdjustments(red))).toBe(false);
    expect(isNeutral(decodeAdjustments({}))).toBe(true);
  });
  it('swaps wheel tints twice, leaving luminance and neutral wheels alone', () => {
    const base = ADJUSTMENTS_DEFAULT.colorBalance;
    const grey = { ...base, shadows: { hue: 45, saturation: 0, luminance: 0.2 } };
    expect(swapWheelColors(grey)).toBe(grey);
    const pair = { ...grey, highlights: { hue: 240, saturation: 0.5, luminance: -0.1 } };
    const swapped = swapWheelColors(pair);
    expect(swapped).toEqual({ ...base, shadows: { ...pair.highlights, luminance: 0.2 }, highlights: { ...pair.shadows, luminance: -0.1 } });
    expect(swapWheelColors(swapped)).toEqual(pair);
  });
  it('is the identity at its defaults', () => {
    const data = new Float32Array([0.1, 0.5, 0.9, 1, 0.3, 0.3, 0.3, 1]);
    const copy = data.slice();
    applyLayer2(data, 2, 1, ADJUSTMENTS_DEFAULT, SRGB_MID_GREY);
    for (let i = 0; i < data.length; i++) expect(data[i]).toBeCloseTo(copy[i]!, 6);
    expect(isNeutral(ADJUSTMENTS_DEFAULT)).toBe(true);
  });

  it('a stop of exposure brightens mid-grey', () => {
    const data = new Float32Array([SRGB_MID_GREY, SRGB_MID_GREY, SRGB_MID_GREY, 1]);
    applyLayer2(data, 1, 1, { ...ADJUSTMENTS_DEFAULT, exposure: 1 }, SRGB_MID_GREY);
    expect(data[0]).toBeGreaterThan(SRGB_MID_GREY + 0.1);
  });

  it('pivots the tone regions on mid-grey', () => {
    expect(tonePosition(SRGB_MID_GREY, SRGB_MID_GREY)).toBeCloseTo(0.5);
    expect(tonePosition(0, SRGB_MID_GREY)).toBe(0);
    expect(tonePosition(1, SRGB_MID_GREY)).toBeCloseTo(1);
  });

  it('curves: the identity is the identity, a point bends it', () => {
    for (const x of [0, 0.25, 0.5, 1]) expect(evaluateCurve(CURVE_IDENTITY, x)).toBeCloseTo(x, 6);
    const { curve } = insertPoint(CURVE_IDENTITY, 0.5, 0.7);
    expect(evaluateCurve(curve, 0.5)).toBeCloseTo(0.7, 6);
  });

  it('decodes Swift curves (CGPoint as [x, y])', () => {
    const a = decodeAdjustments({ curves: { rgb: { points: [[0, 0], [0.5, 0.6], [1, 1]] } }, exposure: 0.5 });
    expect(a.curves.rgb.points).toHaveLength(3);
    expect(a.exposure).toBe(0.5);
    expect(a.enabled).toBe(true);
  });
});
