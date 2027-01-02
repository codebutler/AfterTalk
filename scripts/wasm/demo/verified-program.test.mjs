// verified-program.test.mjs
// Tests that programs from the file host start only with the expected contents.
//
// Run with:
//   node --test scripts/wasm/demo/verified-program.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { PROGRAMS, fetchVerified, loadProgram } from './verified-program.mjs';

const sha256 = (text) => createHash('sha256').update(text).digest('hex');

/** Answers each request with the next of `bodies`, and returns the cache modes that were asked for. */
function serve(t, ...bodies) {
  const modes = [];
  t.mock.method(globalThis, 'fetch', async (_url, { cache }) => {
    modes.push(cache);
    return new Response(bodies.shift());
  });
  return modes;
}

test('the expected contents are returned', async (t) => {
  const modes = serve(t, 'program');
  const bytes = await fetchVerified('https://files.example/a', sha256('program'));
  assert.equal(new TextDecoder().decode(bytes), 'program');
  assert.deepEqual(modes, ['default']);
});

test('an old copy in the browser cache is replaced', async (t) => {
  const modes = serve(t, 'old program', 'program');
  const bytes = await fetchVerified('https://files.example/a', sha256('program'));
  assert.equal(new TextDecoder().decode(bytes), 'program');
  assert.deepEqual(modes, ['default', 'reload']);
});

test('other contents are refused', async (t) => {
  serve(t, 'changed', 'changed');
  await assert.rejects(fetchVerified('https://files.example/a', sha256('program')), /not the expected version/);
});

test('a changed loader does not run', async (t) => {
  t.mock.method(globalThis, 'fetch', async () => new Response('globalThis.changedLoaderRan = true;'));
  await assert.rejects(loadProgram('https://files.example/snow/snow.mjs'), /not the expected version/);
  await assert.rejects(loadProgram('https://files.example/other.mjs'), /Unknown program/);
  assert.equal(globalThis.changedLoaderRan, undefined);
});

test('every emulator of the demo has its sums', () => {
  const { machines } = JSON.parse(readFileSync(new URL('./machines.json', import.meta.url), 'utf8'));
  for (const { id, assets } of machines) {
    const program = PROGRAMS[assets.engineJs.split('/').pop()];
    assert.equal(program?.wasm, assets.engineWasm.split('/').pop(), id);
  }
});
