// launcher.test.mjs
// Node unit tests for the emulator launcher: where engines and disk images may come from, and a
// machine that is closed and opened again while it loads.
//
// Run with:
//   node --test scripts/wasm/demo/launcher.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { createMachineLauncher, resolveAssetBase } from './machines/launcher.mjs';

const ASSET_HOST = 'https://assets.example/demo/';
const manifest = { defaultAssetBaseUrl: ASSET_HOST };

function baseFor(page, configured) {
  return resolveAssetBase(manifest, { location: new URL(page), configured });
}

test('a link can only choose assets from a known host', (t) => {
  t.mock.method(console, 'warn', () => {});
  const site = 'https://site.example/demo/';
  assert.equal(baseFor(site), ASSET_HOST);
  assert.equal(baseFor(`${site}?assets=./assets`), './assets/');
  assert.equal(baseFor(`${site}?assetBase=https://site.example/x/`), 'https://site.example/x/');
  assert.equal(baseFor(`${site}?assets=https://assets.example/other/`), 'https://assets.example/other/');
  for (const other of [
    'https://attacker.example/', '//attacker.example/', 'https://assets.example.attacker.example/',
    'https://assets.example@attacker.example/', 'http://assets.example/', 'data:text/javascript,1//',
    'blob:https://site.example/1', 'http://localhost:9000/', 'https://[bad',
  ]) {
    assert.equal(baseFor(`${site}?assets=${encodeURIComponent(other)}`), ASSET_HOST, other);
  }
});

test('a page on this computer may use another local server, and the configured base always counts', (t) => {
  t.mock.method(console, 'warn', () => {});
  assert.equal(baseFor('http://127.0.0.1:8000/demo/?assets=http://localhost:9000/a'), 'http://localhost:9000/a/');
  assert.equal(baseFor('http://127.0.0.1:8000/demo/?assets=https://attacker.example/'), ASSET_HOST);
  assert.equal(baseFor('https://site.example/demo/', 'https://mirror.example/d'), 'https://mirror.example/d/');
  assert.equal(
    baseFor('https://site.example/demo/?assets=https://mirror.example/e/', 'https://mirror.example/d'),
    'https://mirror.example/e/',
  );
});
