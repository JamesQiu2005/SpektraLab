import { expect, it } from 'vitest';
import { parseCube, sampleCube } from './lut';
const cube = 'LUT_3D_SIZE 2\n1 0 0\n0 0 0\n1 1 0\n0 1 0\n1 0 1\n0 0 1\n1 1 1\n0 1 1';
it('interpolates with red changing fastest and blends intensity', () => {
  const c = parseCube('TITLE "Test"\n# comment\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n' + cube);
  expect(sampleCube([.25,.5,.75], c, .5)).toEqual([.5,.5,.75]);
  expect(sampleCube([0,1,1], c, 1)).toEqual([1,1,1]);
});
it('rejects invalid sizes, domains, 1D tables, non-finite or missing samples', () => {
  for (const bad of [cube.slice(0,-2), cube + '\n0 0 1', 'LUT_1D_SIZE 2\n' + cube,
    'DOMAIN_MAX 2 2 2\n' + cube, cube.replace('2','66'), cube.replace('1','NaN')]) expect(() => parseCube(bad)).toThrow();
});
