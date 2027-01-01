import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  buildChromiumLaunchOptions,
  buildDemoUrl,
  createLineRingBuffer,
  evaluateIdleSamples,
  evaluateRafSamples,
  findEmulatorCrash,
  isBenignEmulatorStderrInfo,
  parseArgs,
  resolveDistDemoPath,
  startStaticServer,
} from './smoke-test.mjs';

test('parseArgs validates --url, --dist, --out-dir, and numeric options', () => {
  const urlOpts = parseArgs(['--url', 'https://codebutler.github.io/AfterTalk/demo/', '--out-dir', '/tmp/shots']);
  assert.equal(urlOpts.url, 'https://codebutler.github.io/AfterTalk/demo/');
  assert.equal(urlOpts.dist, null);
  assert.equal(urlOpts.outDir, '/tmp/shots');

  const distOpts = parseArgs([
    '--dist', 'website/dist',
    '--boot-timeout-ms', '90000',
    '--idle-timeout-ms', '15000',
    '--raf-intervals', '5',
    '--raf-interval-ms', '1000',
  ]);
  assert.equal(distOpts.dist, 'website/dist');
  assert.equal(distOpts.bootTimeoutMs, 90_000);
  assert.equal(distOpts.idleTimeoutMs, 15_000);
  assert.equal(distOpts.rafIntervals, 5);
  assert.equal(distOpts.rafIntervalMs, 1_000);

  assert.throws(() => parseArgs([]), /Specify exactly one/);
  assert.throws(() => parseArgs(['--url', 'https://a.test', '--dist', 'website/dist']), /Specify exactly one/);
  assert.throws(() => parseArgs(['--url', 'https://a.test', '--unknown']), /Unknown argument/);
  assert.throws(() => parseArgs(['--url', 'https://a.test', '--raf-intervals', '2']), /raf-intervals/);
});

test('buildDemoUrl enforces deterministic offline query flags without clobbering existing params', () => {
  assert.equal(
    buildDemoUrl('https://codebutler.github.io/AfterTalk/demo/'),
    'https://codebutler.github.io/AfterTalk/demo/?wisp=off&nonostr=1',
  );
  assert.equal(
    buildDemoUrl('http://127.0.0.1:8080/demo/?profile=ci'),
    'http://127.0.0.1:8080/demo/?profile=ci&wisp=off&nonostr=1',
  );
  assert.equal(
    buildDemoUrl('http://127.0.0.1:8080/demo/?wisp=off&nonostr=1'),
    'http://127.0.0.1:8080/demo/?wisp=off&nonostr=1',
  );
});

test('startStaticServer serves website/dist/demo with COOP/COEP headers and proper MIME types', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'aftertalk-smoke-dist-'));
  try {
    fs.mkdirSync(path.join(tmpDir, 'demo'), { recursive: true });
    fs.writeFileSync(path.join(tmpDir, 'demo', 'index.html'), '<!doctype html><title>Demo</title>');
    fs.writeFileSync(path.join(tmpDir, 'demo', 'app.mjs'), 'export const ok = true;\n');
    fs.writeFileSync(path.join(tmpDir, 'demo', 'AfterTalkGUI.wasm'), Buffer.from([0x00, 0x61, 0x73, 0x6d]));

    const resolved = resolveDistDemoPath(tmpDir);
    assert.equal(resolved.demoPath, '/demo/');

    const srv = await startStaticServer(tmpDir);
    try {
      assert.match(srv.demoUrl, /^http:\/\/127\.0\.0\.1:\d+\/demo\/\?wisp=off&nonostr=1$/);

      const htmlRes = await fetch(srv.demoUrl);
      assert.equal(htmlRes.status, 200);
      assert.equal(htmlRes.headers.get('content-type'), 'text/html; charset=utf-8');
      assert.equal(htmlRes.headers.get('cross-origin-opener-policy'), 'same-origin');
      assert.equal(htmlRes.headers.get('cross-origin-embedder-policy'), 'require-corp');
      assert.equal(htmlRes.headers.get('cross-origin-resource-policy'), 'cross-origin');

      const wasmRes = await fetch(`http://127.0.0.1:${srv.port}/demo/AfterTalkGUI.wasm`);
      assert.equal(wasmRes.status, 200);
      assert.equal(wasmRes.headers.get('content-type'), 'application/wasm');

      const mjsRes = await fetch(`http://127.0.0.1:${srv.port}/demo/app.mjs`);
      assert.equal(mjsRes.status, 200);
      assert.equal(mjsRes.headers.get('content-type'), 'application/javascript; charset=utf-8');

      const missingRes = await fetch(`http://127.0.0.1:${srv.port}/demo/missing.js`);
      assert.equal(missingRes.status, 404);

      const faviconRes = await fetch(`http://127.0.0.1:${srv.port}/favicon.ico`);
      assert.equal(faviconRes.status, 204);
    } finally {
      await srv.close();
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('startStaticServer also supports a direct demo directory containing index.html', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'aftertalk-smoke-direct-'));
  try {
    fs.writeFileSync(path.join(tmpDir, 'index.html'), '<!doctype html><title>Direct</title>');
    const srv = await startStaticServer(tmpDir);
    try {
      assert.match(srv.demoUrl, /^http:\/\/127\.0\.0\.1:\d+\/\?wisp=off&nonostr=1$/);
      const res = await fetch(srv.demoUrl);
      assert.equal(res.status, 200);
      assert.equal(res.headers.get('cross-origin-opener-policy'), 'same-origin');
      assert.equal(res.headers.get('cross-origin-embedder-policy'), 'require-corp');
    } finally {
      await srv.close();
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('evaluateRafSamples passes steady single-loop 60fps and slow SwiftShader 12fps renders', () => {
  const steady60 = [
    { intervalIndex: 0, elapsedMs: 1500, deltaFrames: 90, probeRafTicks: 90, deltaEthTx: 3, fps: 60.0, framesPerRaf: 1.0 },
    { intervalIndex: 1, elapsedMs: 1500, deltaFrames: 91, probeRafTicks: 90, deltaEthTx: 4, fps: 60.7, framesPerRaf: 1.01 },
    { intervalIndex: 2, elapsedMs: 1500, deltaFrames: 89, probeRafTicks: 90, deltaEthTx: 2, fps: 59.3, framesPerRaf: 0.99 },
    { intervalIndex: 3, elapsedMs: 1500, deltaFrames: 90, probeRafTicks: 90, deltaEthTx: 5, fps: 60.0, framesPerRaf: 1.0 },
  ];
  assert.equal(evaluateRafSamples(steady60).ok, true);

  const slowSwiftShader = [
    { intervalIndex: 0, elapsedMs: 1500, deltaFrames: 18, probeRafTicks: 18, deltaEthTx: 2, fps: 12.0, framesPerRaf: 1.0 },
    { intervalIndex: 1, elapsedMs: 1500, deltaFrames: 21, probeRafTicks: 21, deltaEthTx: 3, fps: 14.0, framesPerRaf: 1.0 },
    { intervalIndex: 2, elapsedMs: 1500, deltaFrames: 24, probeRafTicks: 24, deltaEthTx: 3, fps: 16.0, framesPerRaf: 1.0 },
    { intervalIndex: 3, elapsedMs: 1500, deltaFrames: 27, probeRafTicks: 27, deltaEthTx: 4, fps: 18.0, framesPerRaf: 1.0 },
  ];
  assert.equal(evaluateRafSamples(slowSwiftShader).ok, true);
});

test('evaluateRafSamples rejects PR #401 RAF loop multiplication and runaway FPS', () => {
  const multipliedLoop = [
    { intervalIndex: 0, elapsedMs: 1500, deltaFrames: 90, probeRafTicks: 90, deltaEthTx: 2, fps: 60.0, framesPerRaf: 1.0 },
    { intervalIndex: 1, elapsedMs: 1500, deltaFrames: 180, probeRafTicks: 90, deltaEthTx: 3, fps: 120.0, framesPerRaf: 2.0 },
    { intervalIndex: 2, elapsedMs: 1500, deltaFrames: 360, probeRafTicks: 90, deltaEthTx: 4, fps: 240.0, framesPerRaf: 4.0 },
    { intervalIndex: 3, elapsedMs: 1500, deltaFrames: 720, probeRafTicks: 90, deltaEthTx: 6, fps: 480.0, framesPerRaf: 8.0 },
  ];
  const verdict = evaluateRafSamples(multipliedLoop);
  assert.equal(verdict.ok, false);
  assert.ok(verdict.failures.some((f) => f.includes('RAF loop multiplication')));
  assert.ok(verdict.failures.some((f) => f.includes('Monotonic FPS acceleration')));

  const noTraffic = [
    { intervalIndex: 0, elapsedMs: 1500, deltaFrames: 90, probeRafTicks: 90, deltaEthTx: 0, fps: 60.0, framesPerRaf: 1.0 },
    { intervalIndex: 1, elapsedMs: 1500, deltaFrames: 90, probeRafTicks: 90, deltaEthTx: 0, fps: 60.0, framesPerRaf: 1.0 },
    { intervalIndex: 2, elapsedMs: 1500, deltaFrames: 90, probeRafTicks: 90, deltaEthTx: 0, fps: 60.0, framesPerRaf: 1.0 },
  ];
  assert.equal(evaluateRafSamples(noTraffic).ok, false);
});

test('evaluateIdleSamples passes drained state and fails stuck pulses, LEDs, or animation flags', () => {
  assert.equal(
    evaluateIdleSamples([
      { activePulseCount: 0, activePeerPulseCount: 0, activeLEDCount: 0, needsAnimationFrame: false },
      { activePulseCount: 0, activePeerPulseCount: 0, activeLEDCount: 0, needsAnimationFrame: false },
    ]).ok,
    true,
  );

  const stuck = evaluateIdleSamples([
    { activePulseCount: 0, activePeerPulseCount: 0, activeLEDCount: 0, needsAnimationFrame: false },
    { activePulseCount: 1, activePeerPulseCount: 0, activeLEDCount: 2, needsAnimationFrame: true },
  ]);
  assert.equal(stuck.ok, false);
  assert.equal(stuck.failures.length, 3);
});

test('isBenignEmulatorStderrInfo only matches Snow env_logger non-error diagnostics', () => {
  assert.equal(
    isBenignEmulatorStderrInfo('[2026-12-29T16:29:11Z INFO  snow_core::mac::macii::bus] Skipping memory test'),
    true,
  );
  assert.equal(
    isBenignEmulatorStderrInfo('[2026-12-29T16:29:12Z WARN  snow_core::mac::macii::bus] Bus error (read) at unmapped address: F9FFFFFF'),
    true,
  );
  assert.equal(
    isBenignEmulatorStderrInfo('[2026-12-29T16:29:12Z ERROR snow_core::emulator] Fatal panic'),
    false,
  );
  assert.equal(
    isBenignEmulatorStderrInfo('[AfterTalk WebGL2] GL error: 1282'),
    false,
  );
  assert.equal(
    isBenignEmulatorStderrInfo('Uncaught TypeError: Cannot read properties of null'),
    false,
  );
});

test('findEmulatorCrash matches Basilisk II WebAssembly traps but not the app\'s own errors', () => {
  const crash = 'RuntimeError: memory access out of bounds\n' +
    '    at BasiliskII.wasm.op_4228_0_ff(unsigned int) (https://example.test/BasiliskII.wasm:wasm-function[2246]:0xe6f1a)';
  const appTrap = 'RuntimeError: unreachable\n    at AfterTalkGUI.wasm.main (http://127.0.0.1/demo/AfterTalkGUI.wasm)';
  const hostBug = 'TypeError: x is undefined\n    at start (http://127.0.0.1/demo/basilisk-host.mjs:10:1)';
  assert.equal(findEmulatorCrash([hostBug, crash]), crash);
  assert.equal(findEmulatorCrash([appTrap, hostBug]), null);
  assert.equal(findEmulatorCrash([]), null);
});

test('buildChromiumLaunchOptions defaults to full chromium channel with GPU sandbox disabled and stderr crash logging', () => {
  const opts = parseArgs(['--dist', 'website/dist']);
  assert.equal(opts.channel, 'chromium');

  const launch = buildChromiumLaunchOptions(opts);
  assert.equal(launch.headless, true);
  assert.equal(launch.channel, 'chromium');
  assert.equal(launch.executablePath, undefined);
  assert.ok(launch.args.includes('--disable-gpu-sandbox'));
  assert.ok(launch.args.includes('--enable-logging=stderr'));
  assert.ok(launch.args.includes('--log-level=2'));

  const customExec = buildChromiumLaunchOptions(
    parseArgs(['--dist', 'website/dist', '--executable-path', '/usr/bin/chromium']),
  );
  assert.equal(customExec.executablePath, '/usr/bin/chromium');
  assert.equal(customExec.channel, undefined);

  const noChannel = buildChromiumLaunchOptions(
    parseArgs(['--dist', 'website/dist', '--channel', 'none']),
  );
  assert.equal(noChannel.channel, undefined);
});

test('createLineRingBuffer reassembles split chunks and enforces ring capacity', () => {
  const buf = createLineRingBuffer(3);
  buf.append('line1\nli');
  buf.append('ne2\nline3\nline4\npartial');
  assert.deepEqual(buf.snapshot(), ['line2', 'line3', 'line4', 'partial']);
  buf.flush();
  assert.deepEqual(buf.snapshot(), ['line3', 'line4', 'partial']);
});

test('all Swift @_extern(wasm, module: "aftertalk_gui") imports are defined in every JS WASM host', () => {
  const __dirname = path.dirname(fileURLToPath(import.meta.url));
  const repoRoot = path.resolve(__dirname, '../../..');
  const sourcesDir = path.join(repoRoot, 'Sources');

  const swiftExterns = new Set();
  const externRe = /@_extern\s*\(\s*wasm\s*,\s*module:\s*"aftertalk_gui"\s*,\s*name:\s*"([^"]+)"\s*\)/g;
  function walkSwift(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walkSwift(full);
      } else if (entry.name.endsWith('.swift')) {
        const text = fs.readFileSync(full, 'utf8');
        for (const m of text.matchAll(externRe)) {
          swiftExterns.add(m[1]);
        }
      }
    }
  }
  walkSwift(sourcesDir);
  assert.ok(swiftExterns.size >= 50, `Expected >=50 aftertalk_gui externs, found ${swiftExterns.size}`);

  // The demo's host takes the functions for volumes from `yorefs.mjs`.
  for (const relHost of [
    ['scripts/wasm/demo/aftertalk-host.mjs', 'scripts/wasm/demo/yorefs.mjs'],
    ['scripts/wasm/gui/main.js'],
  ]) {
    const hostText = relHost.map((file) => fs.readFileSync(path.join(repoRoot, file), 'utf8')).join('\n');
    const missing = [...swiftExterns].filter((name) => !new RegExp(`\\b${name}\\s*\\(`).test(hostText));
    assert.deepEqual(missing, [], `Missing aftertalk_gui WASM imports in ${relHost.join(' and ')}: ${missing.join(', ')}`);
  }

  // Browser Admin (`/admin/`) delegates WASM instantiation to `gui-host.js` (`scripts/wasm/gui/main.js`)
  // and supplies the live `onAdminConnectLAN` + `onAdminDisconnect` callbacks.
  const adminBoot = fs.readFileSync(path.join(repoRoot, 'scripts/wasm/admin/admin-boot.js'), 'utf8');
  assert.match(adminBoot, /\bonAdminConnectLAN\s*\(/);
  assert.match(adminBoot, /\bonAdminDisconnect\s*\(/);
  assert.match(adminBoot, /gui-host\.js/);
});
