#!/usr/bin/env node
// smoke-test.mjs
// Self-contained headless Chromium Playwright smoke test for the AfterTalk Web Demo.
//
// Verifies end-to-end in a real headless browser (1440x900, ?wisp=off&nonostr=1):
//   1. Zero console.error, zero uncaught pageerror, zero failed local HTTP requests (>= 400), zero WebGL errors
//   2. AfterTalk WASM + WebGL2 canvas boots with non-zero dimensions and non-blank rendered pixels
//   3. Real emulated Classic Mac(s) boot onto the shared browser L2 switch and appear on AfterTalk's
//      Network Map (deviceCount >= 1, activeFabrics includes "etherTalk", packet counters advancing)
//   4. Zero requestAnimationFrame loop multiplication during live ethTx traffic (PR #401 regression guard)
//   5. Titlebar buttons show only on the focused emulator window
//   6. Clean idle settling after stopping emulators (pulses, peer pulses, LEDs, and needsAnimationFrame drain)
//
// Usage:
//   node scripts/wasm/demo/smoke-test.mjs --url https://codebutler.github.io/AfterTalk/demo/
//   node scripts/wasm/demo/smoke-test.mjs --dist website/dist --out-dir /tmp/web-demo-smoke

import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';

export const MIME_TYPES = Object.freeze({
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.ttf': 'font/ttf',
  '.rom': 'application/octet-stream',
  '.dsk': 'application/octet-stream',
  '.hda': 'application/octet-stream',
  '.bin': 'application/octet-stream',
  '.img': 'application/octet-stream',
});

export const ISOLATION_HEADERS = Object.freeze({
  'Cross-Origin-Opener-Policy': 'same-origin',
  'Cross-Origin-Embedder-Policy': 'require-corp',
  'Cross-Origin-Resource-Policy': 'cross-origin',
  'Cache-Control': 'no-store',
});

const DEFAULT_BOOT_TIMEOUT_MS = 120_000;
const DEFAULT_IDLE_TIMEOUT_MS = 25_000;
const DEFAULT_RAF_INTERVALS = 4;
const DEFAULT_RAF_INTERVAL_MS = 1_500;
const DEFAULT_IDLE_STREAK_REQUIRED = 3;
const DEFAULT_IDLE_SAMPLE_MS = 500;
const DEFAULT_OUT_DIR = '/tmp/aftertalk-web-demo-smoke';

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export function printUsage() {
  console.log(`Usage:
  node scripts/wasm/demo/smoke-test.mjs --url <demo-url> [options]
  node scripts/wasm/demo/smoke-test.mjs --dist <website-dist-or-demo-dir> [options]

Options:
  --url <url>                 Live Web Demo URL (appends ?wisp=off&nonostr=1)
  --dist <dir>                Built website/dist (with demo/index.html) or demo dist dir
  --out-dir <dir>             Directory for failure screenshot & telemetry (default: ${DEFAULT_OUT_DIR})
  --boot-timeout-ms <ms>      Timeout for WASM + Classic Mac EtherTalk boot (default: ${DEFAULT_BOOT_TIMEOUT_MS})
  --idle-timeout-ms <ms>      Timeout for Network Map idle settling (default: ${DEFAULT_IDLE_TIMEOUT_MS})
  --raf-intervals <n>         Consecutive RAF sampling intervals (default: ${DEFAULT_RAF_INTERVALS})
  --raf-interval-ms <ms>      Duration per RAF sampling interval in ms (default: ${DEFAULT_RAF_INTERVAL_MS})
  --channel <name>            Playwright Chromium channel (default: chromium; pass "none" for default headless-shell)
  --executable-path <path>    Optional Chromium executable path
  --help                      Show this help message`);
}

export function parseArgs(argv) {
  const opts = {
    url: null,
    dist: null,
    outDir: DEFAULT_OUT_DIR,
    bootTimeoutMs: DEFAULT_BOOT_TIMEOUT_MS,
    idleTimeoutMs: DEFAULT_IDLE_TIMEOUT_MS,
    rafIntervals: DEFAULT_RAF_INTERVALS,
    rafIntervalMs: DEFAULT_RAF_INTERVAL_MS,
    channel: process.env.PLAYWRIGHT_CHROMIUM_CHANNEL || 'chromium',
    executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH || process.env.CHROME_PATH || null,
    help: false,
  };

  const readValue = (index, flag) => {
    if (index + 1 >= argv.length) {
      throw new Error(`Missing value for ${flag}`);
    }
    return argv[index + 1];
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    switch (arg) {
      case '--help':
      case '-h':
        opts.help = true;
        break;
      case '--url':
        opts.url = readValue(i, arg);
        i++;
        break;
      case '--dist':
        opts.dist = readValue(i, arg);
        i++;
        break;
      case '--out-dir':
        opts.outDir = readValue(i, arg);
        i++;
        break;
      case '--boot-timeout-ms':
      case '--timeout-ms':
        opts.bootTimeoutMs = Number(readValue(i, arg));
        i++;
        break;
      case '--idle-timeout-ms':
        opts.idleTimeoutMs = Number(readValue(i, arg));
        i++;
        break;
      case '--raf-intervals':
        opts.rafIntervals = Number(readValue(i, arg));
        i++;
        break;
      case '--raf-interval-ms':
        opts.rafIntervalMs = Number(readValue(i, arg));
        i++;
        break;
      case '--channel':
        opts.channel = readValue(i, arg);
        i++;
        break;
      case '--executable-path':
        opts.executablePath = readValue(i, arg);
        i++;
        break;
      default:
        throw new Error(`Unknown argument: ${arg}`);
    }
  }

  if (!opts.help) {
    if (Boolean(opts.url) === Boolean(opts.dist)) {
      throw new Error('Specify exactly one of --url <url> or --dist <dir>.');
    }
    if (!Number.isFinite(opts.bootTimeoutMs) || opts.bootTimeoutMs < 5_000) {
      throw new Error(`Invalid --boot-timeout-ms: ${opts.bootTimeoutMs}`);
    }
    if (!Number.isFinite(opts.idleTimeoutMs) || opts.idleTimeoutMs < 1_000) {
      throw new Error(`Invalid --idle-timeout-ms: ${opts.idleTimeoutMs}`);
    }
    if (!Number.isInteger(opts.rafIntervals) || opts.rafIntervals < 3) {
      throw new Error(`Invalid --raf-intervals (must be integer >= 3): ${opts.rafIntervals}`);
    }
    if (!Number.isFinite(opts.rafIntervalMs) || opts.rafIntervalMs < 250) {
      throw new Error(`Invalid --raf-interval-ms: ${opts.rafIntervalMs}`);
    }
  }

  return opts;
}

/**
 * Normalizes a target Web Demo URL to always include deterministic offline flags
 * (`wisp=off&nonostr=1`) without clobbering existing query parameters.
 */
export function buildDemoUrl(rawUrl) {
  const url = new URL(rawUrl);
  if (!url.searchParams.has('wisp')) {
    url.searchParams.set('wisp', 'off');
  }
  if (!url.searchParams.has('nonostr')) {
    url.searchParams.set('nonostr', '1');
  }
  return url.toString();
}

/**
 * Resolves the demo entrypoint path inside a local `--dist` directory.
 * Supports both Astro's `website/dist` (containing `demo/index.html`) and a direct
 * demo staging directory (containing `index.html`).
 */
export function resolveDistDemoPath(distDir) {
  const root = path.resolve(distDir);
  if (!fs.existsSync(root) || !fs.statSync(root).isDirectory()) {
    throw new Error(`--dist directory does not exist: ${root}`);
  }
  if (fs.existsSync(path.join(root, 'demo', 'index.html'))) {
    return { rootDir: root, demoPath: '/demo/' };
  }
  if (fs.existsSync(path.join(root, 'index.html'))) {
    return { rootDir: root, demoPath: '/' };
  }
  throw new Error(
    `Could not find demo/index.html or index.html inside --dist directory: ${root}`,
  );
}

/**
 * Starts a local HTTP static file server for `--dist` with accurate MIME types and
 * COOP/COEP/CORP headers required for `SharedArrayBuffer` Classic Mac emulators.
 */
export function startStaticServer(distDir) {
  const { rootDir, demoPath } = resolveDistDemoPath(distDir);
  const resolvedRoot = fs.realpathSync(rootDir);

  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      if (req.method !== 'GET' && req.method !== 'HEAD') {
        res.writeHead(405, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end('Method Not Allowed');
        return;
      }

      let urlPath;
      try {
        urlPath = decodeURIComponent((req.url || '/').split('?')[0]);
      } catch {
        res.writeHead(400, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end('Bad Request');
        return;
      }

      let relPath = urlPath.replace(/^\/+/, '');
      if (!relPath || urlPath.endsWith('/')) {
        relPath = path.posix.join(relPath, 'index.html');
      }

      const candidate = path.resolve(resolvedRoot, relPath);
      if (candidate !== resolvedRoot && !candidate.startsWith(resolvedRoot + path.sep)) {
        res.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end('Forbidden');
        return;
      }

      let filePath = candidate;
      if (fs.existsSync(filePath) && fs.statSync(filePath).isDirectory()) {
        filePath = path.join(filePath, 'index.html');
      }

      if (!fs.existsSync(filePath) || !fs.statSync(filePath).isFile()) {
        // Full Chrome (`--headless=new`) probes `/favicon.ico` at the browser level;
        // return 204 when no root favicon.ico exists so it does not emit a spurious
        // 404 console error while missing demo assets still fail strictly with 404.
        if (urlPath === '/favicon.ico') {
          res.writeHead(204, { ...ISOLATION_HEADERS });
          res.end();
          return;
        }
        res.writeHead(404, {
          'Content-Type': 'text/plain; charset=utf-8',
          ...ISOLATION_HEADERS,
        });
        res.end('Not Found');
        return;
      }

      const stat = fs.statSync(filePath);
      const ext = path.extname(filePath).toLowerCase();
      res.writeHead(200, {
        'Content-Type': MIME_TYPES[ext] || 'application/octet-stream',
        'Content-Length': String(stat.size),
        ...ISOLATION_HEADERS,
      });

      if (req.method === 'HEAD') {
        res.end();
        return;
      }

      const stream = fs.createReadStream(filePath);
      stream.on('error', () => {
        if (!res.headersSent) {
          res.writeHead(500, { 'Content-Type': 'text/plain; charset=utf-8' });
        }
        res.end('Internal Server Error');
      });
      stream.pipe(res);
    });

    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      const baseUrl = `http://127.0.0.1:${port}`;
      const demoUrl = buildDemoUrl(`${baseUrl}${demoPath}`);
      resolve({
        server,
        port,
        rootDir: resolvedRoot,
        demoPath,
        demoUrl,
        close: () => new Promise((done) => {
          server.close(() => done());
          server.closeAllConnections?.();
        }),
      });
    });
  });
}

/**
 * Evaluates consecutive stationary-cursor RAF samples collected during live `ethTx`
 * traffic to detect PR #401-style requestAnimationFrame loop multiplication.
 *
 * Each sample should contain:
 *   { intervalIndex, elapsedMs, deltaFrames, probeRafTicks, deltaEthTx, deltaEthRx, fps, framesPerRaf }
 */
export function evaluateRafSamples(samples) {
  const failures = [];
  if (!Array.isArray(samples) || samples.length < 3) {
    return {
      ok: false,
      failures: [`Expected at least 3 RAF intervals, got ${samples?.length ?? 0}`],
      summary: { intervalCount: samples?.length ?? 0 },
    };
  }

  const totalDeltaEthTx = samples.reduce((sum, s) => sum + (s.deltaEthTx || 0), 0);
  const totalDeltaFrames = samples.reduce((sum, s) => sum + (s.deltaFrames || 0), 0);
  const maxFps = Math.max(...samples.map((s) => s.fps || 0));
  const minFps = Math.min(...samples.map((s) => s.fps || 0));
  const maxFramesPerRaf = Math.max(...samples.map((s) => s.framesPerRaf || 0));
  const avgFramesPerRaf =
    samples.reduce((sum, s) => sum + (s.framesPerRaf || 0), 0) / samples.length;

  if (totalDeltaEthTx <= 0) {
    failures.push('Expected live ethTx packet traffic during RAF stability sampling (totalDeltaEthTx === 0)');
  }

  for (const s of samples) {
    if ((s.deltaFrames || 0) <= 0) {
      failures.push(`Renderer stalled in RAF interval ${s.intervalIndex}: deltaFrames=${s.deltaFrames}`);
    }
    // A single requestAnimationFrame loop renders at most ~1 frame per browser vsync tick.
    // A duplicated RAF chain (PR #401) immediately jumps to ~2.0+ frames per browser RAF tick.
    if (typeof s.framesPerRaf === 'number' && s.probeRafTicks >= 5 && s.framesPerRaf > 1.35) {
      failures.push(
        `RAF loop multiplication detected in interval ${s.intervalIndex}: ` +
        `framesPerRaf=${s.framesPerRaf.toFixed(2)} (${s.deltaFrames} frames / ${s.probeRafTicks} vsync ticks, deltaEthTx=${s.deltaEthTx})`,
      );
    }
    if ((s.fps || 0) > 140) {
      failures.push(
        `Runaway FPS detected in interval ${s.intervalIndex}: fps=${s.fps.toFixed(1)} (deltaEthTx=${s.deltaEthTx})`,
      );
    }
  }

  // Detect monotonic FPS acceleration paired with ethTx traffic (classic PR #401 signature).
  let strictlyIncreasingFps = true;
  for (let i = 1; i < samples.length; i++) {
    if (!((samples[i].fps || 0) > (samples[i - 1].fps || 0) + 1.0)) {
      strictlyIncreasingFps = false;
      break;
    }
  }
  const firstFps = samples[0].fps || 0;
  const lastFps = samples[samples.length - 1].fps || 0;
  const firstRatio = samples[0].framesPerRaf || 0;
  const lastRatio = samples[samples.length - 1].framesPerRaf || 0;

  if (
    strictlyIncreasingFps &&
    totalDeltaEthTx > 0 &&
    firstFps > 0 &&
    lastFps > firstFps * 1.6 &&
    (lastFps > 70 || lastRatio > Math.max(1.25, firstRatio * 1.35))
  ) {
    failures.push(
      `Monotonic FPS acceleration during ethTx traffic: ` +
      `${samples.map((s) => `${s.fps.toFixed(1)}fps(ratio=${(s.framesPerRaf || 0).toFixed(2)},tx=+${s.deltaEthTx})`).join(' -> ')}`,
    );
  }

  return {
    ok: failures.length === 0,
    failures,
    summary: {
      intervalCount: samples.length,
      totalDeltaEthTx,
      totalDeltaFrames,
      minFps: Number(minFps.toFixed(2)),
      maxFps: Number(maxFps.toFixed(2)),
      avgFramesPerRaf: Number(avgFramesPerRaf.toFixed(3)),
      maxFramesPerRaf: Number(maxFramesPerRaf.toFixed(3)),
      strictlyIncreasingFps,
    },
  };
}

/**
 * Evaluates post-stop Network Map idle snapshots to verify pulses, LEDs, and
 * `needsAnimationFrame` drained cleanly and remained quiet without stuck repaints.
 */
export function evaluateIdleSamples(samples) {
  const failures = [];
  if (!Array.isArray(samples) || samples.length === 0) {
    return { ok: false, failures: ['No idle settling samples collected'] };
  }

  for (let i = 0; i < samples.length; i++) {
    const s = samples[i];
    if ((s.activePulseCount || 0) !== 0) {
      failures.push(`Idle sample ${i}: activePulseCount=${s.activePulseCount} (expected 0)`);
    }
    if ((s.activePeerPulseCount || 0) !== 0) {
      failures.push(`Idle sample ${i}: activePeerPulseCount=${s.activePeerPulseCount} (expected 0)`);
    }
    if ((s.activeLEDCount || 0) !== 0) {
      failures.push(`Idle sample ${i}: activeLEDCount=${s.activeLEDCount} (expected 0)`);
    }
    if (s.needsAnimationFrame !== false) {
      failures.push(`Idle sample ${i}: needsAnimationFrame=${s.needsAnimationFrame} (expected false)`);
    }
  }

  return { ok: failures.length === 0, failures };
}

/**
 * Dynamically resolves Playwright from standard module lookup, PLAYWRIGHT_MODULE_PATH,
 * or NODE_PATH so CI and local runs don't need a repo-root node_modules.
 */
export async function loadPlaywright() {
  const explicitPath = process.env.PLAYWRIGHT_MODULE_PATH;
  const candidates = [];
  if (explicitPath) {
    candidates.push(explicitPath);
  }
  candidates.push('playwright', 'playwright-core');

  for (const spec of candidates) {
    try {
      const mod = await import(spec);
      if (mod?.chromium) return mod;
      if (mod?.default?.chromium) return mod.default;
    } catch {
      // Try next resolution strategy
    }
  }

  const nodePathEntries = (process.env.NODE_PATH || '')
    .split(path.delimiter)
    .map((entry) => entry.trim())
    .filter(Boolean);

  for (const dir of nodePathEntries) {
    const req = createRequire(path.join(dir, '__resolve__.cjs'));
    for (const pkgName of ['playwright', 'playwright-core']) {
      try {
        const resolved = req.resolve(pkgName);
        const mod = await import(pathToFileURL(resolved).href);
        if (mod?.chromium) return mod;
        if (mod?.default?.chromium) return mod.default;
      } catch {
        // Continue searching NODE_PATH
      }
    }
  }

  throw new Error(
    'Could not load "playwright" or "playwright-core". Install Playwright (e.g., npm --prefix /tmp/pw install playwright && /tmp/pw/node_modules/.bin/playwright install chromium) and set NODE_PATH=/tmp/pw/node_modules.',
  );
}

function isTransientNavigationError(err) {
  const msg = String(err?.message || err || '');
  return (
    msg.includes('Execution context was destroyed') ||
    msg.includes('Cannot find context with specified id') ||
    msg.includes('Target closed') ||
    msg.includes('navigation')
  );
}

async function safeEvaluate(page, fn, arg) {
  try {
    return await page.evaluate(fn, arg);
  } catch (err) {
    if (isTransientNavigationError(err)) {
      return null;
    }
    throw err;
  }
}

/**
 * Builds Playwright Chromium launch options aligned with `verify-harness.mjs`:
 * full Chrome for Testing (`channel: 'chromium'`, i.e., `--headless=new`) instead of
 * legacy `chrome-headless-shell`, `--disable-gpu-sandbox` for SwiftShader WebGL2 on
 * Linux CI, and stderr error/fatal logging (`--enable-logging=stderr --log-level=2`)
 * so any future crash prints its exact root cause.
 */
export function buildChromiumLaunchOptions(opts = {}) {
  const launchOptions = {
    headless: true,
    args: [
      '--no-sandbox',
      '--disable-setuid-sandbox',
      '--disable-gpu-sandbox',
      '--disable-dev-shm-usage',
      '--use-gl=angle',
      '--use-angle=swiftshader',
      '--enable-unsafe-swiftshader',
      '--enable-webgl',
      '--ignore-gpu-blocklist',
      '--enable-logging=stderr',
      '--log-level=2',
    ],
  };
  if (opts.executablePath) {
    launchOptions.executablePath = opts.executablePath;
  } else if (opts.channel && opts.channel !== 'none') {
    launchOptions.channel = opts.channel;
  }
  return launchOptions;
}

/**
 * Bounded line-reassembling ring buffer for Chromium stderr chunks so stack traces
 * and fatal errors never split mid-line or grow unbounded.
 */
export function createLineRingBuffer(maxLines = 120) {
  const lines = [];
  let remainder = '';

  const pushLine = (line) => {
    if (!line) return;
    lines.push(line);
    if (lines.length > maxLines) {
      lines.shift();
    }
  };

  return {
    append(chunk) {
      const text = remainder + String(chunk ?? '');
      const parts = text.split(/\r?\n/);
      remainder = parts.pop() ?? '';
      for (const line of parts) {
        pushLine(line);
      }
    },
    flush() {
      if (remainder) {
        pushLine(remainder);
        remainder = '';
      }
    },
    snapshot() {
      return remainder ? [...lines, remainder] : [...lines];
    },
  };
}

/**
 * Returns true ONLY for Rust `env_logger` non-error diagnostic lines (INFO/WARN/DEBUG/TRACE)
 * written to Emscripten stderr by the Snow emulator worker (which Emscripten routes to
 * `console.error` by default when `printErr` is unset, e.g. on older deployed builds).
 * Any `ERROR` line from Snow or any other `console.error` always returns false.
 */
export function isBenignEmulatorStderrInfo(text) {
  if (typeof text !== 'string') return false;
  return /^\[\d{4}-\d{2}-\d{2}T[\d:.]+Z\s+(?:INFO|WARN|DEBUG|TRACE)\s+snow(?:_core)?(?:::|\s|\])/.test(text);
}

/**
 * The first uncaught page error thrown inside an emulator's WebAssembly module, or null.
 */
export function findEmulatorCrash(pageErrors) {
  return pageErrors.find(
    (text) => text.startsWith('RuntimeError:') && /BasiliskII\.(wasm|mjs)/.test(text),
  ) ?? null;
}

/** An emulator crashed while its Mac was booting, before AfterTalk could be checked against it. */
export class EmulatorCrashError extends Error {}

export async function runSmokeTest(opts) {
  const startTime = Date.now();
  const playwright = await loadPlaywright();

  let staticServer = null;
  let browserServer = null;
  let browser = null;
  let page = null;
  let currentPhase = 'init';
  let lastKnownMachines = null;
  const stderrBuffer = createLineRingBuffer(120);

  const crashDiagnostics = {
    channel: null,
    executablePath: opts.executablePath || null,
    browserPid: null,
    browserDisconnected: false,
    browserDisconnectedAt: null,
    pageCrashed: false,
    pageCrashedAt: null,
    browserExitCode: null,
    browserExitSignal: null,
    phaseAtFailure: null,
    lastKnownMachines: null,
    stderrTail: [],
  };

  const telemetry = {
    status: 'running',
    targetUrl: null,
    mode: opts.dist ? 'dist' : 'url',
    startedAt: new Date().toISOString(),
    durationMs: 0,
    boot: null,
    canvas: null,
    etherTalk: null,
    rafGuard: null,
    titlebarButtons: null,
    idleSettling: null,
    errors: {
      consoleErrors: [],
      benignWorkerStderrCount: 0,
      pageErrors: [],
      failedLocalRequests: [],
      failedExternalRequests: [],
      webglErrors: 0,
      webglContextLost: false,
    },
    crashDiagnostics,
    lastSnapshot: null,
    failure: null,
    screenshotPath: null,
  };

  try {
    if (opts.dist) {
      staticServer = await startStaticServer(opts.dist);
      telemetry.targetUrl = staticServer.demoUrl;
      console.log(`==> Serving ${staticServer.rootDir} at ${telemetry.targetUrl}`);
    } else {
      telemetry.targetUrl = buildDemoUrl(opts.url);
      console.log(`==> Targeting live URL ${telemetry.targetUrl}`);
    }

    const targetOrigin = new URL(telemetry.targetUrl).origin;
    let demoReady = false;

    const launchOptions = buildChromiumLaunchOptions(opts);
    const launchWithStderrCapture = async (options) => {
      if (typeof playwright.chromium.launchServer === 'function') {
        const srv = await playwright.chromium.launchServer(options);
        const proc = srv.process?.();
        crashDiagnostics.browserPid = proc?.pid ?? null;
        proc?.stderr?.on('data', (chunk) => stderrBuffer.append(chunk));
        proc?.on('exit', (code, signal) => {
          crashDiagnostics.browserExitCode = code;
          crashDiagnostics.browserExitSignal = signal;
        });
        const connected = await playwright.chromium.connect(srv.wsEndpoint());
        return { srv, connected };
      }
      const launched = await playwright.chromium.launch(options);
      return { srv: null, connected: launched };
    };

    try {
      const launched = await launchWithStderrCapture(launchOptions);
      browserServer = launched.srv;
      browser = launched.connected;
      crashDiagnostics.channel = launchOptions.channel || (launchOptions.executablePath ? 'executablePath' : 'default');
    } catch (launchErr) {
      // Fall back to default bundled headless shell only if full `chromium` channel
      // binary is not installed in a custom local environment.
      if (launchOptions.channel && /Executable doesn't exist|Failed to launch/i.test(String(launchErr?.message || launchErr))) {
        console.warn(`==> Chromium channel "${launchOptions.channel}" unavailable; falling back to default Playwright Chromium.`);
        const fallbackOptions = { ...launchOptions };
        delete fallbackOptions.channel;
        const launched = await launchWithStderrCapture(fallbackOptions);
        browserServer = launched.srv;
        browser = launched.connected;
        crashDiagnostics.channel = 'fallback-default';
      } else {
        throw launchErr;
      }
    }

    browser.on('disconnected', () => {
      crashDiagnostics.browserDisconnected = true;
      crashDiagnostics.browserDisconnectedAt = new Date().toISOString();
    });

    const context = await browser.newContext({
      viewport: { width: 1440, height: 900 },
      deviceScaleFactor: 1,
    });
    page = await context.newPage();

    page.on('crash', () => {
      crashDiagnostics.pageCrashed = true;
      crashDiagnostics.pageCrashedAt = new Date().toISOString();
      console.error(
        `==> [Chromium CRASH] Page renderer crashed during phase "${currentPhase}"` +
        (lastKnownMachines ? ` (machines=${JSON.stringify(lastKnownMachines)})` : ''),
      );
    });

    // Track WebGL context loss early before scripts initialize WebGL2.
    await page.addInitScript(() => {
      window.__aftertalkSmokeWebglContextLost = false;
      window.addEventListener(
        'webglcontextlost',
        () => {
          window.__aftertalkSmokeWebglContextLost = true;
        },
        true,
      );
    });

    page.on('console', (msg) => {
      if (msg.type() === 'error') {
        const text = msg.text();
        if (isBenignEmulatorStderrInfo(text)) {
          telemetry.errors.benignWorkerStderrCount++;
        } else {
          telemetry.errors.consoleErrors.push(text);
        }
      }
    });

    page.on('pageerror', (err) => {
      telemetry.errors.pageErrors.push(String(err?.stack || err?.message || err));
    });

    page.on('response', (res) => {
      const status = res.status();
      if (status < 400) return;
      const reqUrl = res.url();
      let origin = '';
      try {
        origin = new URL(reqUrl).origin;
      } catch {}
      const entry = { status, url: reqUrl, method: res.request().method() };
      if (origin === targetOrigin) {
        telemetry.errors.failedLocalRequests.push(entry);
      } else {
        telemetry.errors.failedExternalRequests.push(entry);
      }
    });

    page.on('requestfailed', (req) => {
      const reqUrl = req.url();
      const errorText = req.failure()?.errorText || 'unknown';
      let origin = '';
      try {
        origin = new URL(reqUrl).origin;
      } catch {}
      // Ignore intentional Chromium ERR_ABORTED cancellations caused by boot.js's
      // one-time COOP/COEP Service Worker reload before the demo finishes booting.
      if (!demoReady && errorText === 'net::ERR_ABORTED') {
        return;
      }
      const entry = { errorText, url: reqUrl, method: req.method() };
      if (origin === targetOrigin) {
        telemetry.errors.failedLocalRequests.push(entry);
      } else {
        telemetry.errors.failedExternalRequests.push(entry);
      }
    });

    // 1. Navigate & wait for AfterTalk WASM + WebGL2 boot
    currentPhase = 'wasm-boot';
    console.log(
      `==> Loading Web Demo (1440x900, ?wisp=off&nonostr=1, browser=${crashDiagnostics.channel})...`,
    );
    await page.goto(telemetry.targetUrl, {
      waitUntil: 'domcontentloaded',
      timeout: opts.bootTimeoutMs,
    });

    const bootStart = Date.now();
    let bootProbe = null;
    while (Date.now() - bootStart < opts.bootTimeoutMs) {
      const probe = await safeEvaluate(page, () => {
        const title = document.getElementById('boot-title')?.textContent?.trim() || '';
        const bootStatus = document.getElementById('boot-status')?.textContent?.trim() || '';
        if (title.includes('Failed')) {
          return { fatalError: bootStatus || title };
        }
        const api = window.afterTalkDemo;
        if (!api || !api.isReady) {
          return {
            ready: false,
            crossOriginIsolated: Boolean(window.crossOriginIsolated),
            bootStatus,
          };
        }
        const stats = api.getAfterTalkStats?.() || null;
        const status = api.getAfterTalkStatus?.() || null;
        return {
          ready: true,
          crossOriginIsolated: Boolean(api.crossOriginIsolated),
          stats,
          status,
        };
      });

      if (probe?.fatalError) {
        throw new Error(`Web Demo boot failed: ${probe.fatalError}`);
      }
      if (
        probe?.ready &&
        probe.crossOriginIsolated &&
        probe.status?.nodeAddress &&
        probe.status?.serverRunning &&
        (probe.stats?.frameCount ?? 0) >= 10
      ) {
        bootProbe = probe;
        demoReady = true;
        break;
      }
      await sleep(250);
    }

    if (!bootProbe) {
      throw new Error(`Timed out after ${opts.bootTimeoutMs}ms waiting for AfterTalk WASM boot`);
    }

    const bootElapsedMs = Date.now() - bootStart;
    telemetry.boot = {
      elapsedMs: bootElapsedMs,
      crossOriginIsolated: bootProbe.crossOriginIsolated,
      nodeAddress: bootProbe.status.nodeAddress,
      serverName: bootProbe.status.serverName,
      serverRunning: bootProbe.status.serverRunning,
      initialFrameCount: bootProbe.stats.frameCount,
      initialEthTxCount: bootProbe.status.ethTxCount,
      initialEthRxCount: bootProbe.status.ethRxCount,
    };
    console.log(
      `==> WASM booted in ${bootElapsedMs}ms (node=${bootProbe.status.nodeAddress}, ` +
      `frames=${bootProbe.stats.frameCount}, coi=${bootProbe.crossOriginIsolated})`,
    );

    // 2. Verify WebGL2 canvas dimensions and non-blank rendered pixels
    currentPhase = 'canvas-verify';
    const canvasCheck = await page.evaluate(() => {
      const canvas = document.getElementById('aftertalk-canvas');
      if (!canvas) return { found: false };
      const rect = canvas.getBoundingClientRect();
      const probeW = 160;
      const probeH = 100;
      const sampleCanvas = document.createElement('canvas');
      sampleCanvas.width = probeW;
      sampleCanvas.height = probeH;
      const ctx = sampleCanvas.getContext('2d', { willReadFrequently: true });
      ctx.clearRect(0, 0, probeW, probeH);
      ctx.drawImage(canvas, 0, 0, probeW, probeH);
      const data = ctx.getImageData(0, 0, probeW, probeH).data;
      let nonTransparentPixels = 0;
      let nonBlackOpaquePixels = 0;
      const colorBuckets = new Set();
      for (let i = 0; i < data.length; i += 4) {
        const a = data[i + 3];
        if (a > 0) {
          nonTransparentPixels++;
          const r = data[i];
          const g = data[i + 1];
          const b = data[i + 2];
          if (r > 0 || g > 0 || b > 0) {
            nonBlackOpaquePixels++;
          }
          // Quantize to 5-bit RGB to count genuinely distinct rendered colors
          colorBuckets.add(((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3));
        }
      }
      const stats = window.afterTalkDemo.getAfterTalkStats?.() || {};
      return {
        found: true,
        cssWidth: Math.round(rect.width),
        cssHeight: Math.round(rect.height),
        backingWidth: canvas.width,
        backingHeight: canvas.height,
        drawCalls: stats.drawCalls ?? 0,
        vertices: stats.vertices ?? 0,
        glErrors: (stats.glErrors ?? 0) + (stats.webglErrors ?? 0),
        nonTransparentPixels,
        nonBlackOpaquePixels,
        distinctColors: colorBuckets.size,
      };
    });

    telemetry.canvas = canvasCheck;
    if (!canvasCheck?.found) {
      throw new Error('#aftertalk-canvas element not found');
    }
    if (
      canvasCheck.cssWidth <= 0 ||
      canvasCheck.cssHeight <= 0 ||
      canvasCheck.backingWidth <= 0 ||
      canvasCheck.backingHeight <= 0
    ) {
      throw new Error(`WebGL canvas has zero dimensions: ${JSON.stringify(canvasCheck)}`);
    }
    if (canvasCheck.nonTransparentPixels < 100 || canvasCheck.distinctColors < 4) {
      throw new Error(`WebGL canvas appears blank: ${JSON.stringify(canvasCheck)}`);
    }
    if (canvasCheck.glErrors > 0) {
      throw new Error(`WebGL errors reported after boot: ${canvasCheck.glErrors}`);
    }
    console.log(
      `==> Canvas verified (${canvasCheck.cssWidth}x${canvasCheck.cssHeight}, ` +
      `backing=${canvasCheck.backingWidth}x${canvasCheck.backingHeight}, ` +
      `nonTransparent=${canvasCheck.nonTransparentPixels}, colors=${canvasCheck.distinctColors})`,
    );

    // 3. Wait for real emulated Classic Mac(s) to boot onto the shared L2 switch & Network Map
    currentPhase = 'ethertalk-discovery';
    console.log('==> Waiting for Classic Mac EtherTalk discovery on Network Map...');
    const etherWaitStart = Date.now();
    const baselineTx = bootProbe.status.ethTxCount || 0;
    const baselineRx = bootProbe.status.ethRxCount || 0;
    let etherSnap = null;
    let lastRefreshAt = 0;

    while (Date.now() - etherWaitStart < opts.bootTimeoutMs) {
      const snap = await page.evaluate(() => {
        const api = window.afterTalkDemo;
        const status = api.getAfterTalkStatus?.() || null;
        const sw = api.getSwitchSnapshot?.() || null;
        const machines = (api.manifest?.machines || []).map((m) => {
          const inst = api.getMachine?.(m.id);
          return inst ? { id: m.id, state: inst.state, error: inst.error || null } : null;
        }).filter(Boolean);
        return { status, sw, machines };
      });
      if (Array.isArray(snap?.machines)) {
        lastKnownMachines = snap.machines;
      }

      const emulatorCrash = findEmulatorCrash(telemetry.errors.pageErrors);
      if (emulatorCrash) {
        throw new EmulatorCrashError(
          `Emulator crashed while booting: ${emulatorCrash.split('\n', 1)[0]}`,
        );
      }

      const nm = snap?.status?.networkMap;
      const activeFabrics = Array.isArray(nm?.activeFabrics) ? nm.activeFabrics : [];
      const tx = snap?.status?.ethTxCount || 0;
      const rx = snap?.status?.ethRxCount || 0;
      const switchFrames = snap?.sw?.stats?.totalFrames ?? snap?.sw?.totalFrames ?? 0;
      const countersAdvanced =
        tx > baselineTx &&
        rx > baselineRx &&
        switchFrames > 0 &&
        ((nm?.totalNodePackets || 0) > 0 || rx > 0);

      // Gently nudge NBP discovery every 10s once at least one emulator is running
      // so discovery converges promptly under slow SwiftShader CI runners.
      const anyMacRunning = (snap?.machines || []).some((m) => m.state === 'running');
      if (anyMacRunning && Date.now() - lastRefreshAt > 10_000) {
        lastRefreshAt = Date.now();
        await page.evaluate(() => window.afterTalkDemo?.triggerNBPRefresh?.());
      }

      if (
        (nm?.deviceCount || 0) >= 1 &&
        activeFabrics.includes('etherTalk') &&
        countersAdvanced
      ) {
        etherSnap = snap;
        break;
      }

      await sleep(500);
    }

    if (!etherSnap) {
      throw new Error(
        `Timed out after ${opts.bootTimeoutMs}ms waiting for Classic Mac EtherTalk discovery ` +
        '(expected deviceCount >= 1, activeFabrics includes "etherTalk", advancing packet counters)',
      );
    }

    const etherElapsedMs = Date.now() - etherWaitStart;
    telemetry.etherTalk = {
      elapsedMs: etherElapsedMs,
      deviceCount: etherSnap.status.networkMap.deviceCount,
      nodeCount: etherSnap.status.networkMap.nodeCount,
      activeFabrics: etherSnap.status.networkMap.activeFabrics,
      nodeTitles: etherSnap.status.networkMap.nodeTitles,
      ethTxCount: etherSnap.status.ethTxCount,
      ethRxCount: etherSnap.status.ethRxCount,
      totalNodePackets: etherSnap.status.networkMap.totalNodePackets,
      switchTotalFrames: etherSnap.sw?.stats?.totalFrames ?? etherSnap.sw?.totalFrames ?? 0,
      machines: etherSnap.machines,
    };
    console.log(
      `==> Classic Mac EtherTalk verified in ${etherElapsedMs}ms ` +
      `(devices=${telemetry.etherTalk.deviceCount}, fabrics=${JSON.stringify(telemetry.etherTalk.activeFabrics)}, ` +
      `tx=${telemetry.etherTalk.ethTxCount}, rx=${telemetry.etherTalk.ethRxCount}, ` +
      `nodes=${JSON.stringify(telemetry.etherTalk.nodeTitles)})`,
    );

    // 4. Zero RAF loop multiplication guard (PR #401 regression guard)
    currentPhase = 'raf-guard';
    console.log(
      `==> Checking RAF loop stability (${opts.rafIntervals} x ${opts.rafIntervalMs}ms, stationary cursor, live ethTx)...`,
    );
    await page.mouse.move(1, 1);
    await sleep(300);

    const rafSamples = [];
    for (let idx = 0; idx < opts.rafIntervals; idx++) {
      const sample = await page.evaluate(async (intervalMs) => {
        const api = window.afterTalkDemo;
        const startStats = api.getAfterTalkStats();
        const startStatus = api.getAfterTalkStatus();
        const t0 = performance.now();

        let probeRafTicks = 0;
        let active = true;
        let probeId = 0;
        const step = () => {
          if (!active) return;
          probeRafTicks++;
          probeId = requestAnimationFrame(step);
        };
        probeId = requestAnimationFrame(step);

        // Trigger real EtherTalk NBP transmit traffic (`aftertalk_eth_tx`) during every
        // interval so the PR #401 `aftertalk_eth_tx -> wakeRenderer()` path is directly exercised.
        api.triggerNBPRefresh?.();

        await new Promise((resolve) => setTimeout(resolve, intervalMs));
        active = false;
        if (probeId) cancelAnimationFrame(probeId);

        const elapsedMs = Math.max(1, performance.now() - t0);
        const endStats = api.getAfterTalkStats();
        const endStatus = api.getAfterTalkStatus();
        const deltaFrames = (endStats?.frameCount ?? 0) - (startStats?.frameCount ?? 0);
        const deltaEthTx = (endStatus?.ethTxCount ?? 0) - (startStatus?.ethTxCount ?? 0);
        const deltaEthRx = (endStatus?.ethRxCount ?? 0) - (startStatus?.ethRxCount ?? 0);
        const fps = deltaFrames / (elapsedMs / 1000);
        const framesPerRaf = probeRafTicks > 0 ? deltaFrames / probeRafTicks : 0;

        return {
          elapsedMs: Math.round(elapsedMs),
          deltaFrames,
          probeRafTicks,
          deltaEthTx,
          deltaEthRx,
          fps: Number(fps.toFixed(2)),
          framesPerRaf: Number(framesPerRaf.toFixed(3)),
          endEthTxCount: endStatus?.ethTxCount ?? 0,
          endEthRxCount: endStatus?.ethRxCount ?? 0,
          glErrors: (endStats?.glErrors ?? 0) + (endStats?.webglErrors ?? 0),
        };
      }, opts.rafIntervalMs);

      rafSamples.push({ intervalIndex: idx, ...sample });
    }

    const rafVerdict = evaluateRafSamples(rafSamples);
    telemetry.rafGuard = { ...rafVerdict, samples: rafSamples };
    if (!rafVerdict.ok) {
      throw new Error(`RAF loop guard failed: ${rafVerdict.failures.join('; ')}`);
    }
    console.log(
      `==> RAF guard passed (fps=[${rafSamples.map((s) => s.fps.toFixed(1)).join(', ')}], ` +
      `maxFramesPerRaf=${rafVerdict.summary.maxFramesPerRaf}, totalDeltaEthTx=${rafVerdict.summary.totalDeltaEthTx})`,
    );

    // 5. Titlebar buttons (close, zoom, collapse) show only on the focused emulator window
    currentPhase = 'titlebar-buttons';
    const titlebarStates = await page.evaluate(() => {
      const api = window.afterTalkDemo;
      const windows = [...document.querySelectorAll('.machine-window')]
        .map((el) => ({ id: `machine-${el.dataset.machineId}`, el }));
      return ['aftertalk', ...windows.map((w) => w.id)].map((focusedId) => {
        api.focusWindow(focusedId);
        return {
          focusedId,
          visibleButtons: Object.fromEntries(windows.map(({ id, el }) => [
            id,
            [...el.querySelectorAll('.mac-titlebar button')]
              .filter((btn) => getComputedStyle(btn).visibility === 'visible').length,
          ])),
        };
      });
    });
    telemetry.titlebarButtons = titlebarStates;
    if (titlebarStates.length < 2) {
      throw new Error('No emulator window was open for the titlebar button check');
    }
    for (const { focusedId, visibleButtons } of titlebarStates) {
      for (const [id, count] of Object.entries(visibleButtons)) {
        const expected = id === focusedId ? 3 : 0;
        if (count !== expected) {
          throw new Error(
            `${id} shows ${count} titlebar button(s) while ${focusedId} is focused (expected ${expected})`,
          );
        }
      }
    }
    for (const id of titlebarStates.slice(1).map((t) => t.focusedId)) { // TEMPORARY: proof for the pull request
      await page.evaluate((w) => window.afterTalkDemo.focusWindow(w), id);
      await sleep(1000);
      const shot = (await page.screenshot({ type: 'jpeg', quality: 60 })).toString('base64');
      for (let i = 0; i < shot.length; i += 4000) console.log(`SHOT ${id} ${shot.slice(i, i + 4000)}`);
    }
    console.log(`==> Titlebar buttons verified (${JSON.stringify(titlebarStates)})`);

    // 6. Clean idle settling: stop all emulators and verify pulses/LEDs/needsAnimationFrame
    // drain completely and stay continuously idle across consecutive samples (handling any
    // transient periodic NBP lookup pulse that may fire right after port detach).
    currentPhase = 'idle-settling';
    console.log('==> Stopping emulators and verifying clean Network Map idle settling...');
    const stoppedMachines = await page.evaluate(async () => {
      const api = window.afterTalkDemo;
      const stopped = [];
      for (const m of api.manifest?.machines || []) {
        if (api.getMachine?.(m.id)) {
          await api.stopMachine(m.id);
          stopped.push(m.id);
        }
      }
      return stopped;
    });

    const idleWaitStart = Date.now();
    let drainedAtMs = null;
    let settledStreak = [];
    const recentIdleSamples = [];

    while (Date.now() - idleWaitStart < opts.idleTimeoutMs) {
      const probe = await page.evaluate(() => {
        const status = window.afterTalkDemo.getAfterTalkStatus?.() || null;
        const nm = status?.networkMap || null;
        const stats = window.afterTalkDemo.getAfterTalkStats?.() || null;
        return {
          activePulseCount: nm?.activePulseCount ?? -1,
          activePeerPulseCount: nm?.activePeerPulseCount ?? -1,
          activeLEDCount: nm?.activeLEDCount ?? -1,
          needsAnimationFrame: nm?.needsAnimationFrame ?? true,
          ethTxCount: status?.ethTxCount ?? 0,
          ethRxCount: status?.ethRxCount ?? 0,
          frameCount: stats?.frameCount ?? 0,
        };
      });

      recentIdleSamples.push(probe);
      if (recentIdleSamples.length > 20) recentIdleSamples.shift();

      const isQuiet =
        probe.activePulseCount === 0 &&
        probe.activePeerPulseCount === 0 &&
        probe.activeLEDCount === 0 &&
        probe.needsAnimationFrame === false;

      if (isQuiet) {
        if (drainedAtMs === null) {
          drainedAtMs = Date.now() - idleWaitStart;
        }
        settledStreak.push(probe);
        if (settledStreak.length >= DEFAULT_IDLE_STREAK_REQUIRED) {
          break;
        }
      } else {
        settledStreak = [];
      }

      await sleep(DEFAULT_IDLE_SAMPLE_MS);
    }

    const idleVerdict =
      settledStreak.length >= DEFAULT_IDLE_STREAK_REQUIRED
        ? evaluateIdleSamples(settledStreak)
        : {
            ok: false,
            failures: [
              `Did not reach ${DEFAULT_IDLE_STREAK_REQUIRED} consecutive quiet idle samples within ${opts.idleTimeoutMs}ms ` +
              `(last=${JSON.stringify(recentIdleSamples[recentIdleSamples.length - 1] || null)})`,
            ],
          };

    telemetry.idleSettling = {
      stoppedMachines,
      drainedAtMs,
      settledAtMs: Date.now() - idleWaitStart,
      requiredQuietStreak: DEFAULT_IDLE_STREAK_REQUIRED,
      ok: idleVerdict.ok,
      failures: idleVerdict.failures,
      holdSamples: settledStreak,
      recentSamples: recentIdleSamples.slice(-6),
    };
    if (!idleVerdict.ok) {
      throw new Error(`Idle settling failed: ${idleVerdict.failures.join('; ')}`);
    }
    console.log(
      `==> Idle settling verified (stopped=${JSON.stringify(stoppedMachines)}, ` +
      `drained in ${drainedAtMs}ms, held ${settledStreak.length} consecutive quiet samples cleanly)`,
    );

    // 7. Final zero-error audit (console.error, pageerror, failed local HTTP, WebGL errors)
    currentPhase = 'final-health-audit';
    const finalHealth = await page.evaluate(() => {
      const stats = window.afterTalkDemo?.getAfterTalkStats?.() || {};
      const status = window.afterTalkDemo?.getAfterTalkStatus?.() || null;
      return {
        webglErrors: (stats.glErrors ?? 0) + (stats.webglErrors ?? 0),
        webglContextLost: Boolean(window.__aftertalkSmokeWebglContextLost),
        stats,
        networkMap: status?.networkMap || null,
      };
    });

    telemetry.errors.webglErrors = finalHealth.webglErrors;
    telemetry.errors.webglContextLost = finalHealth.webglContextLost;
    telemetry.lastSnapshot = {
      stats: finalHealth.stats,
      networkMap: finalHealth.networkMap,
    };

    const errorFailures = [];
    if (telemetry.errors.consoleErrors.length > 0) {
      errorFailures.push(`${telemetry.errors.consoleErrors.length} console.error(s)`);
    }
    if (telemetry.errors.pageErrors.length > 0) {
      errorFailures.push(`${telemetry.errors.pageErrors.length} pageerror(s)`);
    }
    if (telemetry.errors.failedLocalRequests.length > 0) {
      errorFailures.push(`${telemetry.errors.failedLocalRequests.length} failed local HTTP request(s)`);
    }
    if (telemetry.errors.webglErrors > 0) {
      errorFailures.push(`${telemetry.errors.webglErrors} WebGL error(s)`);
    }
    if (telemetry.errors.webglContextLost) {
      errorFailures.push('WebGL context lost');
    }
    if (errorFailures.length > 0) {
      throw new Error(`Browser error check failed: ${errorFailures.join(', ')}`);
    }

    stderrBuffer.flush();
    crashDiagnostics.stderrTail = stderrBuffer.snapshot();
    telemetry.status = 'pass';
    telemetry.durationMs = Date.now() - startTime;
    console.log('==> Web Demo Playwright smoke test PASSED');
    console.log(JSON.stringify(telemetry, null, 2));
    return telemetry;
  } catch (err) {
    // Allow a brief window for Chromium to finish flushing any crash stack trace to stderr.
    await sleep(150);
    stderrBuffer.flush();
    crashDiagnostics.phaseAtFailure = currentPhase;
    crashDiagnostics.lastKnownMachines = lastKnownMachines;
    crashDiagnostics.stderrTail = stderrBuffer.snapshot();

    telemetry.status = 'fail';
    telemetry.durationMs = Date.now() - startTime;
    telemetry.failure = String(err?.message || err);

    if (page && !page.isClosed() && !crashDiagnostics.pageCrashed && !crashDiagnostics.browserDisconnected) {
      try {
        telemetry.lastSnapshot = await safeEvaluate(page, () => {
          const api = window.afterTalkDemo;
          const stats = api?.getAfterTalkStats?.() || null;
          const status = api?.getAfterTalkStatus?.() || null;
          const sw = api?.getSwitchSnapshot?.() || null;
          const machines = (api?.manifest?.machines || []).map((m) => {
            const inst = api.getMachine?.(m.id);
            return inst ? { id: m.id, state: inst.state, error: inst.error || null } : null;
          }).filter(Boolean);
          return {
            crossOriginIsolated: Boolean(window.crossOriginIsolated),
            bootTitle: document.getElementById('boot-title')?.textContent?.trim() || '',
            bootStatus: document.getElementById('boot-status')?.textContent?.trim() || '',
            stats,
            networkMap: status?.networkMap || null,
            ethTxCount: status?.ethTxCount ?? null,
            ethRxCount: status?.ethRxCount ?? null,
            nodeAddress: status?.nodeAddress ?? null,
            switchTotalFrames: sw?.stats?.totalFrames ?? sw?.totalFrames ?? null,
            machines,
            webglContextLost: Boolean(window.__aftertalkSmokeWebglContextLost),
          };
        });
        if (telemetry.lastSnapshot?.stats) {
          telemetry.errors.webglErrors =
            (telemetry.lastSnapshot.stats.glErrors ?? 0) +
            (telemetry.lastSnapshot.stats.webglErrors ?? 0);
        }
        telemetry.errors.webglContextLost = Boolean(telemetry.lastSnapshot?.webglContextLost);
      } catch {}

      try {
        fs.mkdirSync(opts.outDir, { recursive: true });
        const shotPath = path.join(opts.outDir, 'smoke-failure.png');
        await page.screenshot({ path: shotPath, fullPage: false });
        telemetry.screenshotPath = shotPath;
      } catch (shotErr) {
        telemetry.screenshotError = String(shotErr?.message || shotErr);
      }
    }

    try {
      fs.mkdirSync(opts.outDir, { recursive: true });
      fs.writeFileSync(
        path.join(opts.outDir, 'smoke-telemetry.json'),
        JSON.stringify(telemetry, null, 2) + '\n',
      );
      if (crashDiagnostics.stderrTail.length > 0) {
        fs.writeFileSync(
          path.join(opts.outDir, 'browser-stderr.log'),
          crashDiagnostics.stderrTail.join('\n') + '\n',
        );
      }
    } catch {}

    console.error('==> Web Demo Playwright smoke test FAILED:', telemetry.failure);
    if (crashDiagnostics.pageCrashed || crashDiagnostics.browserDisconnected || crashDiagnostics.stderrTail.length > 0) {
      console.error(
        `==> Chromium diagnostics: channel=${crashDiagnostics.channel}, phase=${crashDiagnostics.phaseAtFailure}, ` +
        `pageCrashed=${crashDiagnostics.pageCrashed}, browserDisconnected=${crashDiagnostics.browserDisconnected}, ` +
        `exitCode=${crashDiagnostics.browserExitCode}, exitSignal=${crashDiagnostics.browserExitSignal}`,
      );
      if (crashDiagnostics.stderrTail.length > 0) {
        console.error('==> Chromium stderr (tail):\n' + crashDiagnostics.stderrTail.join('\n'));
      }
    }
    console.error(JSON.stringify(telemetry, null, 2));
    throw err;
  } finally {
    if (browser) {
      await browser.close().catch(() => {});
    }
    if (browserServer) {
      await browserServer.close().catch(() => {});
    }
    if (staticServer) {
      await staticServer.close().catch(() => {});
    }
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    printUsage();
    return;
  }
  try {
    await runSmokeTest(opts);
  } catch (err) {
    if (!(err instanceof EmulatorCrashError)) throw err;
    // Basilisk II occasionally crashes at startup and that Mac never recovers, so waiting longer
    // can't help. Start over once in a new browser; a second crash fails the test.
    console.log(`::warning title=Web Demo smoke test::${err.message}. Retrying once.`);
    await runSmokeTest(opts);
  }
}

const isDirectExecution =
  process.argv[1] &&
  import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href;

if (isDirectExecution) {
  main().catch(() => {
    process.exitCode = 1;
  });
}
