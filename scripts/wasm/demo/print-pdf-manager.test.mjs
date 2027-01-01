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

test('An endless print job is stopped, and the next one is still printed', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  t.mock.method(console, 'error', () => {});
  const workers = [];
  globalThis.Worker = class {
    constructor() { workers.push(this); this.received = []; }
    postMessage(message) { this.received.push(message.jobID); }
    terminate() { this.isStopped = true; }
    answer(message) { this.onmessage({ data: message }); }
  };
  t.after(() => { delete globalThis.Worker; });

  const manager = new PrintPDFManager({ gsBaseUrl: './gs/' });
  t.mock.method(manager, '_triggerDownload', () => true);
  const job = (jobID) => manager.handlePrintJob({ jobID }, new TextEncoder().encode('%!PS {} loop'));
  const [endless, next] = [job('1'), job('2')];
  assert.deepEqual(workers[0].received, ['1']);

  // Loading Ghostscript may take as long as it needs.
  t.mock.timers.tick(10 * 60 * 1000);
  workers[0].answer({ type: 'progress', jobID: '1', isConverting: true, message: 'Converting' });
  t.mock.timers.tick(119 * 1000);
  assert.equal(manager.jobs.get('1').status, 'converting');
  t.mock.timers.tick(2 * 1000);
  await endless;
  assert.equal(manager.jobs.get('1').status, 'error');
  assert.equal(workers[0].isStopped, true);

  assert.deepEqual(workers[1].received, ['2']);
  workers[1].answer({ type: 'progress', jobID: '2', isConverting: true, message: 'Converting' });
  workers[1].answer({ type: 'done', jobID: '2', pdfBytes: new TextEncoder().encode('%PDF-1.4\n') });
  await next;
  assert.equal(manager.jobs.get('2').status, 'ready');
  t.mock.timers.tick(10 * 60 * 1000);
  assert.equal(workers[1].isStopped, undefined);
});

test('Old print jobs make room, and too many waiting ones are refused', async (t) => {
  t.mock.method(console, 'error', () => {});
  globalThis.Worker = class { postMessage() {} terminate() {} };
  t.after(() => { delete globalThis.Worker; });
  const revoked = t.mock.method(URL, 'revokeObjectURL');
  const manager = new PrintPDFManager({ gsBaseUrl: './gs/' });
  t.mock.method(manager, '_triggerDownload', () => true);
  const pdf = new TextEncoder().encode('%PDF-1.4\n');

  // One is converted, and 20 wait.
  for (let i = 0; i < 22; i += 1) void manager.handlePrintJob({ jobID: `ps${i}` }, new TextEncoder().encode('%!PS'));
  await new Promise(setImmediate);
  assert.equal(manager.jobs.get('ps20').status, 'converting');
  assert.match(manager.jobs.get('ps21').error, /Too many print jobs/);

  for (let i = 0; i < 60; i += 1) await manager.handlePrintJob({ jobID: `pdf${i}`, payloadKind: 'pdf' }, pdf);
  assert.equal(manager.jobs.size, 50);
  assert.equal(manager.jobOrder.length, 50);
  assert.ok(manager.jobs.has('ps0'), 'jobs that are not finished stay');
  assert.equal(revoked.mock.callCount(), 31);
  assert.equal(manager.openJob('pdf0'), false);
  assert.equal(await manager.getJobPDFBase64('pdf59'), btoa('%PDF-1.4\n'));
});
