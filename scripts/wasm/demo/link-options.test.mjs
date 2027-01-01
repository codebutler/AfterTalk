// link-options.test.mjs
// node --test scripts/wasm/demo/link-options.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { resolveLinkOptions } from './link-options.mjs';

const options = (search, hostname = 'demo.example') => resolveLinkOptions({ search, hostname }).toString();

test('a link cannot choose servers or an identity for a visitor', () => {
  const links = ['nostrRelays=wss%3A%2F%2Fr.example', 'p2pSeed=00', 'wisp=wss%3A%2F%2Fw.example%2F', 'wisp=on', 'nowisp=0'];
  for (const link of links) {
    assert.equal(options(`?${link}&profile=a`), 'profile=a', link);
    for (const host of ['localhost', '127.0.0.1', '[::1]']) assert.equal(options(`?${link}`, host), link);
  }
  assert.equal(options('?wisp=wss%3A%2F%2Fw.example%2F&wisp=off'), '');
});

test('a link can turn the internet relay off', () => {
  for (const link of ['wisp=off', 'nowisp=1']) assert.equal(options(`?${link}`), link);
});
