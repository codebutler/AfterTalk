import test from 'node:test';
import assert from 'node:assert/strict';

import { describeSkippedFiles, readDroppedFiles } from './file-drop.js';

test('a dropped folder is named, and the files beside it still arrive', async () => {
  const folder = { name: 'Games', arrayBuffer: async () => { throw new DOMException('', 'NotFoundError'); } };
  const arrived = [];
  const skipped = await readDroppedFiles(
    [new File(['a'], 'one.txt'), folder, new File(['bc'], 'two.txt')],
    (name, bytes) => arrived.push([name, bytes.byteLength]),
  );
  assert.deepEqual(arrived, [['one.txt', 1], ['two.txt', 2]]);
  assert.deepEqual(skipped, ['Games']);
  assert.match(describeSkippedFiles(skipped).title, /Games/);
  assert.match(describeSkippedFiles(['A', 'B']).body, /A, B/);
});
