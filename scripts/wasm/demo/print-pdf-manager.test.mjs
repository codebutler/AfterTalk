// print-pdf-manager.test.mjs
// Run with:
//   node --test scripts/wasm/demo/print-pdf-manager.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { PrintPDFManager } from './print-pdf-manager.mjs';

test('Open PDF opens a window, and downloads the file only when that is blocked', (t) => {
  const manager = new PrintPDFManager({ gsBaseUrl: './gs/' });
  manager.jobs.set('1', { jobID: '1', status: 'ready', blobUrl: 'blob:x', filename: 'a.pdf' });
  const download = t.mock.method(manager, '_triggerDownload', () => true);
  const page = {};
  // As browsers do: a window asked for with `noopener` is not returned.
  const openWindow = (_url, _target, features = '') => (page.blocked || features.includes('noopener') ? null : page);
  globalThis.window = { open: openWindow };
  t.after(() => { delete globalThis.window; });

  assert.equal(manager.openJob('1'), true);
  assert.equal(download.mock.callCount(), 0);
  assert.equal(page.opener, null);

  page.blocked = true;
  assert.equal(manager.openJob('1'), true);
  assert.equal(download.mock.callCount(), 1);
});
