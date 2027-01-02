// busybox-shell.mjs
// Real BusyBox POSIX `ash` (`sh.wasm`) + `busybox.wasm` interactive shell session
// for the AfterTalk `/demo/` Ghostty Terminal.
//
// Architecture (adapted from Yore's `sh-session.ts`):
// - Runs Yore's `vendor/busybox/sh.wasm` inside a dedicated Worker backed by
//   `SharedArrayBuffer` + `Atomics.wait` (`sync-vfs-bridge.mjs` + `busybox-worker.mjs`).
// - Bridges every WASI filesystem syscall synchronously to `YoreFS` (`yorefs.mjs`),
//   giving real POSIX tools transparent access to both the persisted local WASI VFS
//   (`/`, `/home/aftertalk`, `/tmp`) and live mounted Classic Mac AFP shares (`/Volumes/...`).
// - Dispatches `yore.spawn` / `spawn_pipeline` / `spawn_redirect`
//   and `fork_run` / `fork_capture` / `fork_pipeline` to:
//     * `aft`        -> live `aft-cli.mjs` (EtherTalk Phase 2, AFP, ANA, PPC, YoreFS mounts)
//     * `mount`      -> `yorefs.listMounts()`
//     * `umount`     -> `yorefs.unmount()`
//     * `clear`      -> ANSI screen clear (`\x1b[2J\x1b[H`)
//     * 160 applets  -> real `vendor/busybox/busybox.wasm` (`ls`, `cat`, `grep`, `sed`,
//                       `awk`, `find`, `wc`, `sort`, `uniq`, `head`, `tail`, `hexdump`,
//                       `xxd`, `tar`, `gzip`, `sha256sum`, `vi`, etc.)
// - Tracks live `$PWD`, `$?`, and PS2 continuations via an internal OSC sentinel
//   expanded by `ash`'s `ASH_EXPAND_PRMT` (`PS1="\x1b]1337;AT=$?:$PWD\x07"`).

import { AFT_SUBCOMMANDS, runAftCommand } from './aft-cli.mjs';
import { runXattrCommand } from './xattr-cli.mjs';
import {
  AT_END,
  createSab,
  createServicer,
  createYoreFSAdapter,
  movedOn,
  raiseSignal,
} from './sync-vfs-bridge.mjs';
import { dirname, normalizePath } from './yorefs.mjs';

export const WELCOME_BANNER =
  "AfterTalk Shell — run 'aft help' to explore AppleTalk & AFP commands.";

const SH_WASM_URL = new URL('./vendor/busybox/sh.wasm', import.meta.url);
const BUSYBOX_WASM_URL = new URL('./vendor/busybox/busybox.wasm', import.meta.url);
const APPLETS_JSON_URL = new URL('./vendor/busybox/applets.json', import.meta.url);
const WORKER_URL = new URL('./busybox-worker.mjs', import.meta.url);

// Sentinel OSC markers emitted by sh.wasm's PS1/PS2 (stripped before Ghostty).
const OSC_PREFIX = '\x1b]1337;AT';
const PS1_ENV = '\x1b]1337;AT=$?:$PWD\x07';
const PS2_ENV = '\x1b]1337;AT_PS2\x07';

const FULLSCREEN_APPLETS = new Set(['vi', 'less', 'more', 'hexedit']);
/** They read text from a pipe, and keys from the terminal all the same. */
const PAGERS = new Set(['less', 'more']);

const ASH_BUILTINS = [
  'alias', 'bg', 'break', 'cd', 'command', 'continue', 'echo', 'eval', 'exec',
  'exit', 'export', 'false', 'fg', 'getopts', 'hash', 'jobs', 'kill', 'local',
  'printf', 'pwd', 'read', 'return', 'set', 'shift', 'sleep', 'test', 'trap',
  'true', 'type', 'ulimit', 'umask', 'unalias', 'unset', 'wait',
];

const HOST_COMMANDS = ['aft', 'mount', 'umount', 'unmount', 'xattr', 'clear'];

const enc = new TextEncoder();
const dec = new TextDecoder();

// ── Cross-Runtime Asset & Worker Loader (Browser + Node worker_threads) ─────

const isNodeRuntime =
  typeof window === 'undefined' &&
  typeof process !== 'undefined' &&
  Boolean(process.versions?.node);

let nodeFsPromise = null;
let nodeWorkerThreadsPromise = null;

async function readAssetBytes(url) {
  if (isNodeRuntime && url.protocol === 'file:') {
    nodeFsPromise ??= import('node:fs');
    const fs = await nodeFsPromise;
    return new Uint8Array(fs.readFileSync(url));
  }
  const res = await fetch(url);
  if (!res.ok) throw new Error(`Failed to fetch ${url}: HTTP ${res.status}`);
  return new Uint8Array(await res.arrayBuffer());
}

let cachedAssetsPromise = null;

export function loadBusyBoxAssets() {
  return (cachedAssetsPromise ??= (async () => {
    const [shBytes, busyboxBytes, appletsBytes] = await Promise.all([
      readAssetBytes(SH_WASM_URL),
      readAssetBytes(BUSYBOX_WASM_URL),
      readAssetBytes(APPLETS_JSON_URL),
    ]);
    const [shModule, busyboxModule] = await Promise.all([
      WebAssembly.compile(shBytes),
      WebAssembly.compile(busyboxBytes),
    ]);
    const applets = JSON.parse(dec.decode(appletsBytes));
    const appletSet = new Set(applets);
    return { shModule, busyboxModule, applets, appletSet };
  })());
}

async function spawnRuntimeWorker() {
  if (isNodeRuntime) {
    nodeWorkerThreadsPromise ??= import('node:worker_threads');
    const { Worker: NodeWorker } = await nodeWorkerThreadsPromise;
    const w = new NodeWorker(WORKER_URL);
    return {
      postMessage: (msg) => w.postMessage(msg),
      terminate: () => { void w.terminate(); },
      onMessage: (fn) => w.on('message', fn),
      onError: (fn) => w.on('error', fn),
    };
  }
  const w = new Worker(WORKER_URL, { type: 'module' });
  return {
    postMessage: (msg) => w.postMessage(msg),
    terminate: () => w.terminate(),
    onMessage: (fn) => { w.onmessage = (e) => fn(e.data); },
    onError: (fn) => { w.onerror = (e) => fn(e); },
  };
}

// ── Async Stdin / Pipe Queue ────────────────────────────────────────────────

function makeSinkQueue() {
  const chunks = [];
  /** What came after the end of file. Only `drain()` returns it. */
  const late = [];
  let isEof = false;
  let waiter = null;
  const peekWaiters = [];

  const notifyPeek = () => {
    for (const w of peekWaiters.splice(0)) w();
  };

  return {
    push(bytes) {
      const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
      if (isEof) {
        late.push(u8);
        return;
      }
      notifyPeek();
      if (waiter) {
        const r = waiter;
        waiter = null;
        r(u8);
      } else {
        chunks.push(u8);
      }
    },
    eof() {
      if (isEof) return;
      isEof = true;
      notifyPeek();
      if (waiter) {
        const r = waiter;
        waiter = null;
        r(null);
      }
    },
    /** Takes out everything that nobody has read. */
    drain() {
      return [...chunks.splice(0), ...late.splice(0)];
    },
    /** At most `size` bytes. What is left is for the next reader, which may be another program. */
    read(size = Infinity) {
      if (chunks.length > 0) {
        const chunk = chunks.shift();
        if (chunk.length <= size) return Promise.resolve(chunk);
        chunks.unshift(chunk.subarray(size));
        return Promise.resolve(chunk.subarray(0, size));
      }
      if (isEof) return Promise.resolve(null);
      return new Promise((resolve) => {
        waiter = (bytes) => {
          if (bytes && bytes.length > size) {
            chunks.unshift(bytes.subarray(size));
            resolve(bytes.subarray(0, size));
          } else {
            resolve(bytes);
          }
        };
      });
    },
    waitReadable(ms) {
      if (chunks.length > 0 || isEof) return Promise.resolve(true);
      if (ms <= 0) return Promise.resolve(false);
      return new Promise((resolve) => {
        const timer = setTimeout(() => resolve(false), ms);
        peekWaiters.push(() => {
          clearTimeout(timer);
          resolve(true);
        });
      });
    },
  };
}

/** The names in `/dev` that stand for a descriptor of the program that opens them. */
const STD_DEVICES = new Map([['/dev/stdin', 0], ['/dev/stdout', 1], ['/dev/stderr', 2]]);

// ── What a Descriptor Stands For ────────────────────────────────────────────
// A stream is `{ read(size), waitReadable(ms), write(bytes), isTty }`. `read` gives null at the end, and `write`
// may return a promise of the time when there is room for more. `fromTerminal` marks the keyboard input.

const EMPTY_STREAM = {
  read: () => Promise.resolve(null),
  waitReadable: () => Promise.resolve(true),
  write: () => {},
  isTty: false,
};

/** How much a pipe takes before its writer has to wait. Linux has the same limit (pipe(7)). */
const PIPE_CAPACITY = 64 * 1024;

/**
 * A pipe between two programs. Writing to it when its reader has ended calls `onBroken`, which must stop the
 * writer, as SIGPIPE would.
 */
function makePipe(onBroken) {
  const queue = makeSinkQueue();
  let length = 0;
  let isClosed = false;
  let waiting = [];
  const letWritersGo = () => {
    for (const resolve of waiting.splice(0)) resolve();
  };
  return {
    isPipe: true,
    isTty: false,
    async read(size) {
      const bytes = await queue.read(size);
      length -= bytes?.length ?? 0;
      if (length < PIPE_CAPACITY) letWritersGo();
      return bytes;
    },
    waitReadable: (ms) => queue.waitReadable(ms),
    write(bytes) {
      if (isClosed) {
        onBroken();
        return undefined;
      }
      length += bytes.length;
      queue.push(bytes);
      return length < PIPE_CAPACITY ? undefined : new Promise((resolve) => { waiting.push(resolve); });
    },
    /** The writer has ended. */
    end: () => queue.eof(),
    /** The reader has ended. */
    close() {
      isClosed = true;
      queue.drain();
      letWritersGo();
    },
  };
}

function bytesStream(bytes, position = new BigInt64Array(1)) {
  return {
    ...EMPTY_STREAM,
    read(size = Infinity) {
      const pos = Number(position[0]);
      if (pos >= bytes.length) return Promise.resolve(null);
      const chunk = bytes.subarray(pos, pos + Math.min(size, READ_SIZE));
      position[0] += BigInt(chunk.length);
      return Promise.resolve(chunk);
    },
  };
}

const READ_SIZE = 16384;

/** A file that the shell has open, from the place where the shell or its last program was. */
function fileStream(vfs, { path, position, append }) {
  let lastWrite = Promise.resolve();
  let hasWritten = false;
  let error = null;
  return {
    ...EMPTY_STREAM,
    async read(size = Infinity) {
      let from;
      let bytes;
      // When another program has read the same bytes meanwhile, they are its own.
      do {
        from = Atomics.load(position, 0);
        bytes = await vfs.read(path, Number(from), Math.min(size, READ_SIZE));
      } while (!movedOn(position, from, bytes.length));
      return bytes.length > 0 ? bytes : null;
    },
    write(bytes) {
      hasWritten = true;
      lastWrite = lastWrite.then(async () => {
        if (error) return;
        // Another program may write here at the same time, so this takes its place in the file first.
        await vfs.write(path, append ? AT_END : Number(Atomics.add(position, 0, BigInt(bytes.length))), bytes);
        if (append) Atomics.store(position, 0, BigInt((await vfs.stat(path))?.size ?? 0));
      }).catch((err) => { error = err; });
      return lastWrite;
    },
    /** Stores what was written. Fails when the file system refuses it. */
    async store() {
      await lastWrite;
      if (error) throw error;
      if (hasWritten) await vfs.close(path);
    },
    path,
  };
}

/** What a shell's descriptors stand for when nothing has redirected them. */
const PLAIN_DESCRIPTORS = {
  fds: [[0, 0], [1, 1], [2, 2]],
  entries: [{ stream: 0 }, { stream: 1 }, { stream: 2 }],
};

// ── Cooked/Raw TTY Line Discipline (for foreground applets & fullscreen TUIs) ─

class LineDiscipline {
  constructor({ onEcho, onLine, onRaw, onSignal, onEof }) {
    this._onEcho = onEcho || (() => {});
    this._onLine = onLine || (() => {});
    this._onRaw = onRaw || (() => {});
    this._onSignal = onSignal || (() => {});
    this._onEof = onEof || (() => {});
    this._line = [];
    this.canonical = true;
    this.echo = true;
    this.isig = true;
  }

  /** Takes out the line that has not been finished with Enter. */
  takeUnfinishedLine() {
    return Uint8Array.from(this._line.splice(0));
  }

  setMode(mode) {
    if (mode === 'raw') {
      this.canonical = false;
      this.echo = false;
      this.isig = false;
    } else {
      this.canonical = true;
      this.echo = true;
      this.isig = true;
    }
  }

  write(bytes) {
    if (!this.canonical) {
      if (bytes.length > 0) this._onRaw(bytes);
      return;
    }
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      if (this.isig) {
        if (b === 0x03) {
          this._line = [];
          if (this.echo) this._onEcho(enc.encode('^C\r\n'));
          this._onSignal('SIGINT');
          continue;
        }
        if (b === 0x1a) {
          this._line = [];
          if (this.echo) this._onEcho(enc.encode('^Z\r\n'));
          this._onSignal('SIGTSTP');
          continue;
        }
      }
      if (b === 0x0d || b === 0x0a) {
        this._line.push(0x0a);
        if (this.echo) this._onEcho(enc.encode('\r\n'));
        const out = Uint8Array.from(this._line);
        this._line = [];
        this._onLine(out);
      } else if (b === 0x04) {
        if (this._line.length === 0) {
          this._onEof();
        } else {
          const out = Uint8Array.from(this._line);
          this._line = [];
          this._onLine(out);
        }
      } else if (b === 0x7f || b === 0x08) {
        if (this._line.length > 0) {
          // A character has up to four bytes (RFC 3629): a first one and then 0x80 to 0xBF.
          let start = this._line.length - 1;
          while (start > 0 && (this._line[start] & 0xc0) === 0x80) start--;
          this._eraseEcho(this._line.splice(start));
        }
      } else if (b === 0x15) {
        this._eraseEcho(this._line.splice(0));
      } else {
        this._line.push(b);
        if (this.echo) this._onEcho(Uint8Array.of(b));
      }
    }
  }

  _eraseEcho(bytes) {
    const width = textWidth(dec.decode(Uint8Array.from(bytes)));
    if (this.echo && width > 0) this._onEcho(enc.encode('\b \b'.repeat(width)));
  }
}

// ── Streaming OSC Marker Filter ─────────────────────────────────────────────
// Strips `\x1b]1337;AT=<rc>:<cwd>\x07` and `\x1b]1337;AT_PS2\x07` from sh.wasm
// stderr without ever passing those internal markers to Ghostty.

export class OscMarkerFilter {
  constructor({ onPs1, onPs2, onPass }) {
    this._onPs1 = onPs1;
    this._onPs2 = onPs2;
    this._onPass = onPass;
    this._buf = '';
    // Its own, because it keeps the first half of a character until the next chunk.
    this._decoder = new TextDecoder();
  }

  feed(bytes) {
    const text = this._buf + this._decoder.decode(bytes, { stream: true });
    this._buf = '';
    let i = 0;
    let out = '';

    while (i < text.length) {
      const idx = text.indexOf('\x1b]', i);
      if (idx === -1) {
        // Hold trailing lone ESC in case it starts `\x1b]` on the next chunk
        if (text.endsWith('\x1b')) {
          out += text.slice(i, -1);
          this._buf = '\x1b';
        } else {
          out += text.slice(i);
        }
        break;
      }

      if (idx > i) out += text.slice(i, idx);

      const rem = text.slice(idx);
      if (rem.length < OSC_PREFIX.length) {
        if (OSC_PREFIX.startsWith(rem)) {
          this._buf = rem;
          break;
        }
        out += '\x1b]';
        i = idx + 2;
        continue;
      }

      if (!rem.startsWith(OSC_PREFIX)) {
        out += '\x1b]';
        i = idx + 2;
        continue;
      }

      const bel = rem.indexOf('\x07');
      if (bel === -1) {
        // Guard against malformed unbounded OSC
        if (rem.length > 4096) {
          out += rem;
          break;
        }
        this._buf = rem;
        break;
      }

      const payload = rem.slice(OSC_PREFIX.length, bel);
      if (payload === '_PS2') {
        this._onPs2();
      } else if (payload.startsWith('=')) {
        const rest = payload.slice(1);
        const colon = rest.indexOf(':');
        if (colon >= 0) {
          const code = Number.parseInt(rest.slice(0, colon), 10);
          const pwd = rest.slice(colon + 1);
          this._onPs1(Number.isFinite(code) ? code : 0, pwd);
        }
      }
      i = idx + bel + 1;
    }

    if (out.length > 0) {
      this._onPass(enc.encode(out));
    }
  }
}

/** The answer to a command for a shell that has ended. */
const SHELL_EXITED = {
  exitCode: 1,
  stdout: '',
  stderr: 'The shell has exited. Close this Terminal window and open a new one.\n',
};

// ── Helper Utilities ────────────────────────────────────────────────────────

const ZERO_WIDTH = /[\p{Mn}\p{Me}\u200b-\u200d\ufe00-\ufe0f]/u;
const DOUBLE_WIDTH = /[\u1100-\u115f\u2e80-\u303e\u3041-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6\p{Emoji_Presentation}]/u;

/** How many columns of the terminal `ch` takes (*Unicode Standard Annex #11*, East Asian Width). */
function charWidth(ch) {
  if (ZERO_WIDTH.test(ch)) return 0;
  return DOUBLE_WIDTH.test(ch) ? 2 : 1;
}

function textWidth(text) {
  let width = 0;
  for (const ch of text) width += charWidth(ch);
  return width;
}

/** Where the cursor is after `text`, printed from the left edge of a terminal with `cols` columns. */
function endOfText(text, cols) {
  let row = 0;
  let col = 0;
  for (const ch of text) {
    const width = charWidth(ch);
    if (col + width > cols) {
      row++;
      col = 0;
    }
    col += width;
  }
  return { row, col };
}

function commonPrefix(list) {
  if (!list.length) return '';
  let p = list[0];
  for (let i = 1; i < list.length; i++) {
    while (!list[i].startsWith(p) && p.length > 0) p = p.slice(0, -1);
  }
  return p;
}

/** Quotes `str` so that the shell takes every character of it as it is. */
export function shellQuote(str) {
  if (str !== '' && !/[^\w@%+=:,./-]/.test(str)) return str;
  return `'${str.replaceAll("'", "'\\''")}'`;
}

/** As `shellQuote()`, but leaves a leading `~/` outside the quotes, where it still means home. */
function quoteTyped(str) {
  return str.startsWith('~/') ? `~/${str.length > 2 ? shellQuote(str.slice(2)) : ''}` : shellQuote(str);
}

/**
 * The last word of `text` as the shell reads it: where it starts, and its value without quotes
 * and backslashes. *POSIX.1-2017, Shell Command Language*, section 2.2 (Quoting).
 */
function lastShellWord(text) {
  let start = 0;
  let value = '';
  let quote = '';
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    const next = text[i + 1];
    if (quote === "'") {
      if (ch === "'") quote = '';
      else value += ch;
    } else if (ch === '\\' && next !== undefined && (!quote || '$`"\\'.includes(next))) {
      value += next;
      i++;
    } else if (quote) {
      if (ch === '"') quote = '';
      else value += ch;
    } else if (ch === "'" || ch === '"') {
      quote = ch;
    } else if (/[\s;|&<>()]/.test(ch)) {
      start = i + 1;
      value = '';
    } else {
      value += ch;
    }
  }
  return { start, value };
}

function concatBytes(chunks) {
  let total = 0;
  for (const c of chunks) total += c.length;
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.length;
  }
  return out;
}

function resolveAgainstCwd(cwd, p) {
  const abs = p.startsWith('/') ? p : (cwd === '/' ? '' : cwd) + '/' + p;
  const parts = [];
  for (const seg of abs.split('/')) {
    if (!seg || seg === '.') continue;
    if (seg === '..') parts.pop();
    else parts.push(seg);
  }
  return '/' + parts.join('/');
}

// ── BusyBoxShell ────────────────────────────────────────────────────────────

export class BusyBoxShell {
  /**
   * @param {object} opts
   * @param {import('./yorefs.mjs').YoreFS} opts.yorefs
   * @param {(chunk: string|Uint8Array) => void} opts.write
   * @param {() => void} [opts.onClear]
   * @param {(name: string, args: object, opts?: object) => Promise<object>} [opts.callMCPTool]
   * @param {() => object|null} [opts.getStatus]
   * @param {() => object|null} [opts.getSwitchSnapshot]
   * @param {() => object|null} [opts.getVNetSnapshot]
   * @param {(cwd: string) => void} [opts.onCwdChange]
   * @param {string} [opts.initialCwd='/home/aftertalk']
   * @param {{ cols: number, rows: number }} [opts.winsize]
   */
  constructor({
    yorefs,
    write,
    onClear = null,
    callMCPTool = null,
    getStatus = null,
    getSwitchSnapshot = null,
    getVNetSnapshot = null,
    onCwdChange = null,
    initialCwd = '/home/aftertalk',
    winsize = { cols: 80, rows: 24 },
  }) {
    if (!yorefs) throw new Error('BusyBoxShell requires a YoreFS instance.');
    this.yorefs = yorefs;
    this.write = write;
    this.onClear = onClear;
    this.callMCPTool = callMCPTool;
    this.getStatus = getStatus;
    this.getSwitchSnapshot = getSwitchSnapshot;
    this.getVNetSnapshot = getVNetSnapshot;
    this.onCwdChange = onCwdChange;

    this.home = yorefs.home || '/home/aftertalk';
    this.cwd = normalizePath(initialCwd, '/', this.home);
    this._winCols = winsize?.cols || 80;
    this._winRows = winsize?.rows || 24;

    // Interactive prompt editor state
    this.line = '';
    this.cursor = 0;
    this.history = [];
    this.historyIdx = -1;
    this.historyDraft = '';
    this._killBuf = '';
    this._escBuf = '';
    this._promptMode = 'ps1'; // 'ps1' | 'ps2'
    this._atPrompt = false;
    /** Whether the shell waits for a new command, not for the rest of one or for input of its `read`. */
    this._awaitsCommand = false;
    this._promptPainted = false;
    /** How many rows the cursor is below the start of the prompt. */
    this._cursorRow = 0;
    /** What was typed or pasted while a command started. It is taken as input at the next prompt. */
    this._typeAhead = '';

    // Runtime state
    this._disposed = false;
    this._started = false;
    this._booted = false;
    this._exited = false;
    this._readyPromise = null;
    this._resolveReady = null;
    this._assets = null;
    this._vfsAdapter = createYoreFSAdapter(yorefs);
    this._rootSab = null;
    this._rootWorker = null;
    this._childWorkers = new Set();
    this._fgAborters = new Set();
    this._fullscreenUsers = 0;

    // Stdin routing
    this._ashQueue = makeSinkQueue();
    this._currentSink = this._ashQueue;

    // Command capture / transcript
    this._transcript = [];
    this._activeCapture = null; // { stdoutChunks, stderrChunks, resolve, suppressPrompt }
    this._pendingCommandQueue = [];
    this._lastExitCode = 0;

    // Cooked/raw line discipline for foreground applets
    this._ld = new LineDiscipline({
      onEcho: (b) => this._emitBytes(b),
      onRaw: (b) => this._currentSink.push(b),
      onLine: (b) => this._currentSink.push(b),
      onSignal: (sig) => {
        if (sig === 'SIGINT') this._interruptForeground();
      },
      onEof: () => {
        if (this._currentSink !== this._ashQueue) {
          this._currentSink.eof();
        } else {
          this._ashQueue.eof();
        }
      },
    });

    this._controllingTerminal = {
      read: () => (this._currentSink === this._ashQueue
        ? this._withForeground((q) => q.read())
        : this._currentSink.read()),
      write: (b) => this._emitBytes(b),
      readable: (ms) => this._currentSink.waitReadable(ms),
    };
  }

  getTranscriptText() {
    return this._transcript.join('');
  }

  formatPrompt() {
    if (this._promptMode === 'ps2') return '> ';
    let displayCwd = this.cwd;
    if (displayCwd === this.home) displayCwd = '~';
    else if (displayCwd.startsWith(this.home + '/')) {
      displayCwd = '~' + displayCwd.slice(this.home.length);
    }
    return `\x1b[1;34maftertalk\x1b[0m:\x1b[36m${displayCwd}\x1b[0m$ `;
  }

  _emitBytes(bytes) {
    if (!bytes || bytes.length === 0) return;
    const str = dec.decode(bytes);
    this._transcript.push(str);
    if (this._transcript.length > 4000) {
      this._transcript.splice(0, this._transcript.length - 3000);
    }
    this.write(bytes);
  }

  _emitStr(str) {
    if (!str) return;
    this._emitBytes(enc.encode(str));
  }

  _emitStdout(bytes) {
    if (!bytes || bytes.length === 0) return;
    if (this._activeCapture) {
      this._activeCapture.stdoutChunks.push(bytes instanceof Uint8Array ? bytes.slice() : enc.encode(String(bytes)));
    }
    if (!this._activeCapture?.silent) {
      this._emitBytes(bytes instanceof Uint8Array ? bytes : enc.encode(String(bytes)));
    }
  }

  _emitStderr(bytes) {
    if (!bytes || bytes.length === 0) return;
    if (this._activeCapture) {
      this._activeCapture.stderrChunks.push(bytes instanceof Uint8Array ? bytes.slice() : enc.encode(String(bytes)));
    }
    if (!this._activeCapture?.silent) {
      this._emitBytes(bytes instanceof Uint8Array ? bytes : enc.encode(String(bytes)));
    }
  }

  _paintPrompt() {
    this._promptPainted = true;
    this._emitStr(this.formatPrompt());
    this._cursorRow = this._placeOf(0).row;
  }

  /** Where character `index` of the line is, from the start of the prompt. */
  _placeOf(index) {
    const prompt = this.formatPrompt().replace(/\x1b\[[0-9;]*m/g, '');
    const place = endOfText(prompt + this.line.slice(0, index), this._winCols);
    // After the last column comes the next row.
    return place.col === this._winCols ? { row: place.row + 1, col: 0 } : place;
  }

  /** Prints the prompt and the line again, over all rows that they took, and places the cursor. */
  _redrawLine() {
    const end = this._placeOf(this.line.length);
    const cursor = this._placeOf(this.cursor);
    let out = this._cursorRow > 0 ? `\x1b[${this._cursorRow}A` : '';
    out += `\r\x1b[J${this.formatPrompt()}${this.line}`;
    // A terminal goes to the next row only when there is something to print on it.
    if (end.col === 0 && end.row > 0) out += '\r\n';
    if (end.row > cursor.row) out += `\x1b[${end.row - cursor.row}A`;
    if (end.row !== cursor.row || end.col !== cursor.col) {
      out += cursor.col > 0 ? `\r\x1b[${cursor.col}C` : '\r';
    }
    this._cursorRow = cursor.row;
    this._promptPainted = true;
    this._emitStr(out);
  }

  /** Goes on below the line, also when the cursor is in an earlier row of it. */
  _leaveLine() {
    const down = this._placeOf(this.line.length).row - this._cursorRow;
    this._emitStr(`${down > 0 ? `\x1b[${down}B` : ''}\r\n`);
    this._cursorRow = 0;
  }

  _updateCwd(nextCwd) {
    if (!nextCwd) return;
    const norm = normalizePath(nextCwd, '/', this.home);
    if (norm !== this.cwd) {
      this.cwd = norm;
      try { this.onCwdChange?.(this.cwd); } catch {}
    }
  }

  resize(cols, rows) {
    if (cols > 0) this._winCols = cols;
    if (rows > 0) this._winRows = rows;
    if (this._atPrompt) this._cursorRow = this._placeOf(this.cursor).row;
    if (this._fullscreenUsers > 0) {
      // Wake a blocked TUI (vi) so it re-queries TIOCGWINSZ and reflows immediately.
      this._currentSink.push(Uint8Array.of(0));
    }
  }

  /**
   * Compiles/caches `sh.wasm` & `busybox.wasm`, prints the 1-line welcome banner,
   * boots the BusyBox `ash` worker, and resolves once the initial prompt is ready.
   */
  async start({ printBanner = true } = {}) {
    if (this._started) return this._readyPromise;
    this._started = true;

    if (typeof SharedArrayBuffer !== 'function') {
      const msg = 'SharedArrayBuffer is unavailable (COOP/COEP cross-origin isolation required).\r\n';
      this._emitStr(msg);
      throw new Error(msg.trim());
    }

    if (printBanner) {
      this._emitStr(`${WELCOME_BANNER}\r\n`);
    }

    // Ensure initial cwd exists in YoreFS (e.g. `/home/aftertalk`)
    try {
      const st = await this.yorefs.stat(this.cwd);
      if (!st) await this.yorefs.mkdir(this.cwd, { recursive: true });
    } catch {}

    this._assets = await loadBusyBoxAssets();

    this._readyPromise = new Promise((resolve, reject) => {
      this._resolveReady = resolve;
      this._rejectReady = reject;
    });

    const sab = createSab();
    this._rootSab = sab;

    const oscFilter = new OscMarkerFilter({
      onPs1: (exitCode, pwd) => {
        this._booted = true;
        this._lastExitCode = exitCode;
        this._updateCwd(pwd);
        this._promptMode = 'ps1';
        this._atPrompt = true;
        this._awaitsCommand = true;
        this._finishCapture(exitCode);
      },
      onPs2: () => {
        this._promptMode = 'ps2';
        this._atPrompt = true;
        this._awaitsCommand = false;
      },
      onPass: (b) => {
        if (!this._booted) return; // Suppress BusyBox's internal startup banner
        this._emitStderr(b);
      },
    });

    const rootSpawnEnv = this._makeSpawnEnv([
      { ...EMPTY_STREAM, isTty: true, fromTerminal: true },
      { ...EMPTY_STREAM, isTty: true, write: (b) => this._emitStdout(b) },
      { ...EMPTY_STREAM, isTty: true, write: (b) => this._emitStderr(b) },
    ]);

    const servicer = createServicer(sab, this._vfsAdapter, {
      terminal: this._controllingTerminal,
      winsize: () => ({ cols: this._winCols, rows: this._winRows }),
      stdin: () => {
        this._atPrompt = true;
        if (!this._promptPainted && !this._activeCapture?.silent) {
          if (this.line.length > 0) this._redrawLine();
          else this._paintPrompt();
        }
        if (this._resolveReady) {
          const res = this._resolveReady;
          this._resolveReady = null;
          this._rejectReady = null;
          res();
        }
        this._drainPendingCommands();
        this._replayTypeAhead();
        return this._ashQueue.read();
      },
      stdinReadable: (ms) => this._ashQueue.waitReadable(ms),
      ...rootSpawnEnv,
    });

    const worker = await spawnRuntimeWorker();
    this._rootWorker = worker;

    worker.onMessage((m) => {
      if (this._disposed) return;
      if (m.t === 'go') {
        void servicer.service(m.longBlock, m.descriptors);
      } else if (m.t === 'out') {
        if (!this._booted) return; // Suppress BusyBox's internal startup banner
        this._emitStdout(m.b);
      } else if (m.t === 'err') {
        oscFilter.feed(m.b);
      } else if (m.t === 'exit') {
        this._emitStr(`\r\n[ash exited ${m.code}]\r\n`);
        this._shellExited(m.code ?? 0);
        worker.terminate();
      }
    });

    worker.onError((err) => {
      const detail = err?.message || err?.error?.message || String(err);
      this._emitStr(`\r\n[sh.wasm error: ${detail}]\r\n`);
      this._shellExited(1);
      if (this._rejectReady) {
        const rej = this._rejectReady;
        this._rejectReady = null;
        this._resolveReady = null;
        rej(new Error(detail));
      }
    });

    worker.postMessage({
      mode: 'sh',
      module: this._assets.shModule,
      sab,
      argv: ['sh'],
      env: {
        HOME: this.home,
        USER: 'aftertalk',
        PATH: '/bin',
        PWD: this.cwd,
        TERM: 'xterm-256color',
        PS1: PS1_ENV,
        PS2: PS2_ENV,
      },
      cwd: this.cwd,
      hasTerminal: true,
      tty: true,
      stdinIsTty: true,
    });

    return this._readyPromise;
  }

  /** Whether `ash` has ended, after `exit`, Ctrl-D or a crash. This shell can't run anything more. */
  get hasExited() {
    return this._exited;
  }

  /** Answers the commands that wait for a shell that is gone. */
  _shellExited(exitCode) {
    if (this._exited) return;
    this._exited = true;
    this._atPrompt = false;
    this._awaitsCommand = false;
    this._typeAhead = '';
    this._finishCapture(exitCode);
    for (const { resolve } of this._pendingCommandQueue.splice(0)) resolve({ ...SHELL_EXITED });
  }

  _finishCapture(exitCode) {
    const cap = this._activeCapture;
    if (!cap) return;
    this._activeCapture = null;
    cap.resolve({
      exitCode,
      stdout: dec.decode(concatBytes(cap.stdoutChunks)),
      stderr: dec.decode(concatBytes(cap.stderrChunks)),
    });
  }

  // ── Foreground / Spawn / Fork Engine ──────────────────────────────────────

  async _withForeground(fn) {
    const q = makeSinkQueue();
    const prev = this._currentSink;
    this._currentSink = q;
    try {
      return await fn(q);
    } finally {
      q.eof();
      this._currentSink = prev;
      // Whatever the program left is for the next one: for the shell, its next command.
      const unread = concatBytes([...q.drain(), this._ld.takeUnfinishedLine()]);
      if (unread.length > 0) {
        if (prev === this._ashQueue) this._typeAhead += dec.decode(unread);
        else prev.push(unread);
      }
    }
  }

  _interruptForeground() {
    // Abort any running foreground applet workers (e.g. BusyBox pipeline / grep / sleep)
    if (this._fgAborters.size > 0) {
      for (const ac of Array.from(this._fgAborters)) {
        try { ac.abort(); } catch {}
      }
    }
    if (this._currentSink !== this._ashQueue) {
      this._currentSink.drain();
      this._currentSink.eof();
    }
    if (this._rootSab) {
      raiseSignal(this._rootSab, 2); // SIGINT
    }
  }

  /** Stores what programs wrote. One that is still running gets errors when it writes to or closes its file. */
  async saveFiles() {
    await this._vfsAdapter.sync().catch(() => {});
  }

  /** Stores what programs wrote, and fails without losing it when that is not possible. */
  async flushFiles() {
    await this._vfsAdapter.flush();
  }

  async _runCommand(ctx) {
    const cmd = ctx.argv[0];
    if (!cmd) return 0;

    // These use YoreFS directly, so what programs wrote before must be stored.
    if (HOST_COMMANDS.includes(cmd)) {
      try {
        await this.flushFiles();
      } catch (err) {
        ctx.stderr.write(enc.encode(`${cmd}: can't save '${err.path}': ${err.message}\n`));
      }
    }

    // 1. Live AfterTalk `aft` CLI
    if (cmd === 'aft') {
      const res = await runAftCommand(ctx.argv.slice(1), {
        yorefs: this.yorefs,
        cwd: ctx.cwd,
        callMCPTool: this.callMCPTool,
        getStatus: this.getStatus,
        getSwitchSnapshot: this.getSwitchSnapshot,
        getVNetSnapshot: this.getVNetSnapshot,
        isTTY: Boolean(ctx.tty),
      });
      if (res.stdout) ctx.stdout.write(enc.encode(res.stdout));
      if (res.stderr) ctx.stderr.write(enc.encode(res.stderr));
      return res.exitCode;
    }

    // 2. YoreFS `mount`
    if (cmd === 'mount') {
      const mounts = this.yorefs.listMounts();
      if (mounts.length === 0) {
        ctx.stdout.write(
          enc.encode("(no mounted AFP volumes — run 'aft afp mount <host> <volume>')\n"),
        );
      } else {
        const lines = mounts.map((m) => {
          const mode = m.readOnly ? 'ro' : 'rw';
          return `${m.sourceURL} on ${m.path} (afp, ${mode})`;
        });
        ctx.stdout.write(enc.encode(lines.join('\n') + '\n'));
      }
      return 0;
    }

    // 3. YoreFS `umount` / `unmount`
    if (cmd === 'umount' || cmd === 'unmount') {
      const target = ctx.argv[1];
      if (!target) {
        ctx.stderr.write(enc.encode('usage: umount <mountpoint>\n'));
        return 1;
      }
      const norm = normalizePath(target, ctx.cwd, this.home);
      let removed;
      try {
        removed = await this.yorefs.unmount(norm);
      } catch (err) {
        ctx.stderr.write(enc.encode(`umount: ${norm}: ${err.message}\n`));
        return 1;
      }
      if (!removed) {
        ctx.stderr.write(enc.encode(`umount: ${norm}: not mounted\n`));
        return 1;
      }
      ctx.stdout.write(enc.encode(`Unmounted ${norm}\n`));
      return 0;
    }

    // 4. macOS-style `xattr` (inspect/edit WASI VFS extended attributes)
    if (cmd === 'xattr') {
      const res = await runXattrCommand(ctx.argv.slice(1), {
        yorefs: this.yorefs,
        cwd: ctx.cwd,
      });
      if (res.stdoutBytes && res.stdoutBytes.byteLength > 0) {
        ctx.stdout.write(res.stdoutBytes);
      }
      if (res.stderr) ctx.stderr.write(enc.encode(res.stderr));
      return res.exitCode;
    }

    // 5. Terminal `clear`
    if (cmd === 'clear') {
      this.onClear?.();
      ctx.stdout.write(enc.encode('\x1b[2J\x1b[H'));
      return 0;
    }

    // 6. Real BusyBox applet (`vendor/busybox/busybox.wasm`)
    if (this._assets?.appletSet.has(cmd)) {
      const isFullscreen = Boolean(
        (ctx.stdinIsTty && FULLSCREEN_APPLETS.has(cmd)) || (ctx.tty && PAGERS.has(cmd)),
      );
      if (isFullscreen) {
        this._fullscreenUsers++;
        this._ld.setMode('raw');
      }
      try {
        return await this._runBusyBoxApplet(ctx, isFullscreen);
      } finally {
        if (isFullscreen) {
          this._fullscreenUsers--;
          if (this._fullscreenUsers === 0) this._ld.setMode('canonical');
          this._currentSink.drain(); // Keys for a program that is gone are not commands.
        }
      }
    }

    ctx.stderr.write(enc.encode(`sh: ${cmd}: not found\n`));
    return 127;
  }

  async _runBusyBoxApplet(ctx, isFullscreen) {
    const sab = createSab();
    const servicer = createServicer(sab, this._vfsAdapter, {
      // A line from the terminal is for this program. From a file or a pipe, the next one reads what this one leaves.
      stdin: (size) => ctx.stdin.read(ctx.stdinIsTty === false ? size : undefined),
      stdinReadable: ctx.stdinIsTty === false ? (ms) => ctx.stdin.waitReadable(ms) : undefined,
      stdoutWrite: (b) => ctx.stdout.write(b),
      stdinIsTty: ctx.stdinIsTty !== false,
      terminal: ctx.terminal,
      winsize: () => ({ cols: this._winCols, rows: this._winRows }),
    });

    const worker = await spawnRuntimeWorker();
    this._childWorkers.add(worker);

    const ac = new AbortController();
    if (!ctx.background) this._fgAborters.add(ac); // Ctrl-C is for the others.

    const argv = ctx.argv[0] === 'busybox' ? ctx.argv : ['busybox', ...ctx.argv];
    // The shell's exported variables. A program starts in the folder that `PWD` names.
    const env = { ...ctx.env, PWD: ctx.cwd };
    if (isFullscreen) env.TERM = 'xterm';
    else {
      env.COLUMNS ??= String(this._winCols);
      env.LINES ??= String(this._winRows);
    }

    return new Promise((resolve) => {
      let settled = false;
      /** What `cp` copied, by destination: `{ src, dst, isFolder }`. The last one to a path counts. */
      const copies = new Map();
      const finish = (code) => {
        if (settled) return;
        settled = true;
        ctx.signal?.removeEventListener?.('abort', onAbort);
        ac.signal.removeEventListener('abort', onAbort);
        this._fgAborters.delete(ac);
        this._childWorkers.delete(worker);
        worker.terminate();
        resolve(code);
      };
      const onAbort = () => {
        finish(130);
        void this.saveFiles(); // It had no chance to close its files.
      };
      ctx.signal?.addEventListener?.('abort', onAbort);
      ac.signal.addEventListener('abort', onAbort);
      if (ctx.signal?.aborted) {
        onAbort();
        return;
      }

      worker.onMessage((m) => {
        if (m.t === 'go') void servicer.service(m.longBlock);
        else if (m.t === 'out') ctx.stdout.write(m.b);
        else if (m.t === 'err') ctx.stderr.write(m.b);
        else if (m.t === 'copied') copies.set(m.dst, m);
        else if (m.t === 'exit') void this._copyMacMetadata(copies, ctx).then((kept) => finish(m.code || (kept ? 0 : 1)));
      });
      worker.onError((err) => {
        const msg = err?.message || err?.error?.message || 'worker error';
        ctx.stderr.write(enc.encode(`${ctx.argv[0]}: ${msg}\n`));
        finish(1);
      });

      worker.postMessage({
        mode: 'busybox',
        module: this._assets.busyboxModule,
        applets: this._assets.applets,
        sab,
        argv,
        env,
        cwd: ctx.cwd,
        tty: ctx.tty !== false,
        stdinIsTty: ctx.stdinIsTty !== false,
        hasTerminal: Boolean(ctx.terminal),
        blockingStdout: Boolean(ctx.stdout.isPipe),
      });
    });
  }

  /**
   * Gives what `cp` copied its resource forks and Finder information, which a program here can't see.
   * Without them a Classic Mac application is useless.
   * @returns whether all copies have them
   */
  async _copyMacMetadata(copies, ctx) {
    if (copies.size === 0) return true;
    await this.saveFiles();
    let kept = true;
    for (const { src, dst, isFolder } of copies.values()) {
      try {
        await this.yorefs.copyMacMetadata(src, dst, { isFolder });
      } catch (err) {
        ctx.stderr.write(enc.encode(`cp: '${dst}' has no resource fork or Finder information: ${err.message}\n`));
        kept = false;
      }
    }
    return kept;
  }

  /**
   * How a shell starts programs and forks. `streams` is what it got from whoever started it: its descriptors stand
   * for these, by number, or for files that it has opened itself. Every function gets them as `descriptors`
   * (see busybox-worker.mjs), because a program starts with the descriptors of its shell (POSIX 2.12).
   *
   * @param {object} [options]
   * @param {AbortSignal} [options.signal] - Stops all that this shell has started
   * @param {boolean} [options.background] - Whether Ctrl-C leaves it alone
   */
  _makeSpawnEnv(streams, { signal, background = false } = {}) {
    const isInteractive = !background && streams.some((stream) => stream.fromTerminal);

    /** Calls `fn` with this shell's streams. Keys go to what it starts, until that ends. */
    const withStreams = (fn) => {
      if (!isInteractive) return fn(streams);
      return this._withForeground((q) => fn(streams.map((stream) => (stream.fromTerminal
        ? { ...stream, read: (size) => q.read(size), waitReadable: (ms) => q.waitReadable(ms) }
        : stream))));
    };

    /**
     * Calls `run` with what the descriptors stand for: a map from descriptor to stream. Afterwards what was written
     * is stored.
     */
    const withOpenFiles = ({ fds, entries } = PLAIN_DESCRIPTORS, run) => withStreams(async (own) => {
      const opened = entries.map((entry) => {
        if (entry.stream !== undefined) return own[entry.stream];
        if (entry.bytes) return bytesStream(entry.bytes, entry.position);
        if (entry.terminal) return this._terminalStream();
        return fileStream(this._vfsAdapter, entry);
      });
      const open = new Map(fds.map(([fd, index]) => [fd, opened[index]]));
      let exitCode = await run(open);
      for (const stream of opened) {
        try {
          await stream.store?.();
        } catch (err) {
          open.get(2)?.write(enc.encode(`sh: can't save '${stream.path}': ${err?.message || err}\n`));
          exitCode ||= 1;
        }
      }
      return exitCode;
    });

    const runProgram = ({ argv, cwd, env, stdin = EMPTY_STREAM, stdout = EMPTY_STREAM, stderr = EMPTY_STREAM, stop = signal }) =>
      this._runCommand({
        argv,
        env,
        cwd,
        stdin,
        stdout,
        stderr,
        tty: stdout.isTty,
        stdinIsTty: stdin.isTty,
        terminal: this._controllingTerminal,
        signal: stop,
        background,
      }).catch((err) => {
        stderr.write(enc.encode(`${argv[0]}: ${err?.message || err}\n`));
        return 1;
      });

    /**
     * Connects `count` stages with pipes, starts them with `runStage(index, { stdin, stdout, signal })`, and gives
     * the exit code of the last one. Without `stdin` or `stdout`, a stage has that of the whole pipeline.
     */
    const runStages = async (count, runStage) => {
      const aborters = Array.from({ length: count }, () => new AbortController());
      const stopAll = () => aborters.forEach((ac) => ac.abort());
      signal?.addEventListener('abort', stopAll);
      const pipes = aborters.slice(0, -1).map((ac) => makePipe(() => ac.abort()));
      const codes = await Promise.all(aborters.map(async (ac, i) => {
        const code = await runStage(i, { stdin: pipes[i - 1], stdout: pipes[i], signal: ac.signal });
        pipes[i]?.end();
        pipes[i - 1]?.close();
        return code;
      }));
      signal?.removeEventListener('abort', stopAll);
      return codes.at(-1);
    };

    const spawn = (argv, cwd, env, descriptors) => {
      const pwd = cwd || this.cwd;
      if (cwd) this._updateCwd(cwd);
      return withOpenFiles(descriptors, (open) =>
        runProgram({ argv, env, cwd: pwd, stdin: open.get(0), stdout: open.get(1), stderr: open.get(2) }));
    };

    const spawnPipeline = (stages, cwd, env, descriptors) => {
      const pwd = cwd || this.cwd;
      if (cwd) this._updateCwd(cwd);
      return withOpenFiles(descriptors, (open) => runStages(stages.length, (i, pipes) => runProgram({
        argv: stages[i],
        env,
        cwd: pwd,
        stdin: pipes.stdin ?? open.get(0),
        stdout: pipes.stdout ?? open.get(1),
        stderr: open.get(2),
        stop: pipes.signal,
      })));
    };

    const spawnRedirect = (argv, redirs, cwd, env, descriptors) => {
      const pwd = cwd || this.cwd;
      if (cwd) this._updateCwd(cwd);
      // Redirections apply in order (POSIX 2.7): `>f 2>&1` is not `2>&1 >f`.
      return withOpenFiles(descriptors, async (open) => {
        const fail = (message) => {
          open.get(2)?.write(enc.encode(`sh: ${message}\n`));
          return 1;
        };
        const files = [];

        for (const { fd, op, path } of redirs) {
          if (op === 3) {
            open.set(fd, bytesStream(enc.encode(path))); // The text of a here-document.
            continue;
          }
          if (op === 4) {
            const copied = path === '-' ? EMPTY_STREAM : open.get(Number(path));
            if (!copied) return fail(`${path}: bad file descriptor`);
            open.set(fd, copied);
            continue;
          }
          const targetPath = resolveAgainstCwd(pwd, path);
          if (STD_DEVICES.has(targetPath)) {
            const device = open.get(STD_DEVICES.get(targetPath));
            if (!device) return fail(`can't open ${path}: no such device`);
            open.set(fd, device);
          } else if (targetPath === '/dev/tty') {
            open.set(fd, this._terminalStream());
          } else if (targetPath === '/dev/null') {
            open.set(fd, EMPTY_STREAM);
          } else if (op === 2) {
            try {
              await this.saveFiles();
              open.set(fd, bytesStream(await this.yorefs.readFile(targetPath)));
            } catch {
              return fail(`can't open ${path}: no such file`);
            }
          } else {
            // The shell opens redirections before it runs the command (POSIX 2.9.1), so a folder that isn't there
            // stops it here. Writing the file at the end would make the folder.
            const parent = dirname(targetPath);
            if (parent === '/dev') return fail(`can't create ${path}: Permission denied`);
            const folder = await this.yorefs.stat(parent).catch(() => null);
            if (folder?.type !== 'dir') return fail(`can't create ${path}: nonexistent directory`);
            const file = { chunks: [], path: targetPath, append: op === 1 };
            files.push(file);
            open.set(fd, {
              ...EMPTY_STREAM,
              write: (b) => { file.chunks.push(b instanceof Uint8Array ? b.slice() : enc.encode(String(b))); },
            });
          }
        }

        const stderr = open.get(2);
        let exitCode = await runProgram({
          argv, env, cwd: pwd, stdin: open.get(0), stdout: open.get(1), stderr,
        });
        for (const col of files) {
          const combined = concatBytes(col.chunks);
          try {
            await this.saveFiles();
            if (col.append) await this.yorefs.appendFile(col.path, combined);
            else await this.yorefs.writeFile(col.path, combined);
          } catch (err) {
            stderr?.write(enc.encode(`${col.path}: ${err?.message || err}\n`));
            exitCode = 1;
          }
        }
        return exitCode;
      });
    };

    /**
     * Runs `block` in a new shell, with the streams `own` and the descriptors of this one, but with `replaced`
     * (descriptor -> stream) instead of some of them.
     */
    const runForkChild = async (block, own, { fds, entries } = PLAIN_DESCRIPTORS, replaced = new Map(), options = {}) => {
      const childStreams = [];
      const childEntries = [];
      const origins = []; // The stream or the entry here that each of `childEntries` stands for.
      const childFds = fds.map(([fd, index]) => {
        const entry = entries[index];
        const origin = replaced.get(fd) ?? (entry.stream !== undefined ? own[entry.stream] : entry);
        let childIndex = origins.indexOf(origin);
        if (childIndex < 0) {
          childIndex = origins.push(origin) - 1;
          childEntries.push(origin === entry
            ? entry
            : { stream: childStreams.push(origin) - 1, isTty: origin.isTty });
        }
        return [fd, childIndex];
      });
      const streamOf = (fd) => {
        const entry = childEntries[childFds.find(([childFd]) => childFd === fd)?.[1]];
        return entry?.stream !== undefined ? childStreams[entry.stream] : null;
      };

      const inBackground = background || Boolean(options.background);
      const ac = new AbortController();
      const childSab = createSab();
      const childServicer = createServicer(childSab, this._vfsAdapter, {
        streams: childStreams,
        terminal: this._controllingTerminal,
        winsize: () => ({ cols: this._winCols, rows: this._winRows }),
        ...this._makeSpawnEnv(childStreams, { signal: ac.signal, background: inBackground }),
      });

      let w;
      try {
        w = await spawnRuntimeWorker();
      } catch {
        return 127;
      }
      return new Promise((resolve) => {
        this._childWorkers.add(w);
        if (!inBackground) this._fgAborters.add(ac);
        const stop = options.signal ?? (options.background ? undefined : signal);
        const stopChild = () => ac.abort();
        let settled = false;
        const done = (code) => {
          if (settled) return;
          settled = true;
          stop?.removeEventListener('abort', stopChild);
          this._fgAborters.delete(ac);
          this._childWorkers.delete(w);
          w.terminate();
          resolve(code);
        };
        ac.signal.addEventListener('abort', () => {
          done(130);
          void this.saveFiles();
        });
        stop?.addEventListener('abort', stopChild);
        if (stop?.aborted || this._disposed) {
          stopChild();
          return;
        }

        w.onMessage((m) => {
          if (m.t === 'go') {
            void childServicer.service(m.longBlock, m.descriptors);
          } else if (m.t === 'err') {
            (streamOf(2) ?? own[2])?.write(m.b);
          } else if (m.t === 'exit') {
            done(m.code ?? 0);
          }
        });
        w.onError(() => done(127));
        w.postMessage({
          mode: 'sh',
          module: this._assets.shModule,
          sab: childSab,
          argv: ['sh', '--fs'],
          env: {
            HOME: this.home,
            USER: 'aftertalk',
            PATH: '/bin',
            PWD: this.cwd,
            TERM: 'xterm-256color',
          },
          cwd: this.cwd,
          forkBlock: block,
          hasTerminal: true,
          tty: Boolean(streamOf(1)?.isTty),
          stdinIsTty: Boolean(streamOf(0)?.isTty),
          descriptors: { fds: childFds, entries: childEntries },
        });
      });
    };

    /** The descriptors that read the keyboard read nothing in `$(...)` and in the background. */
    const withoutKeyboard = (own) => own.map((stream) => (stream.fromTerminal ? EMPTY_STREAM : stream));

    const forkRun = async (block, bg, descriptors) => {
      if (bg) {
        void runForkChild(block, withoutKeyboard(streams), descriptors, undefined, { background: true });
        return 0;
      }
      return withStreams((own) => runForkChild(block, own, descriptors));
    };

    const forkCapture = async (block, descriptors) => {
      const chunks = [];
      const output = { ...EMPTY_STREAM, write: (b) => { chunks.push(b); } };
      const status = await runForkChild(block, withoutKeyboard(streams), descriptors, new Map([[1, output]]));
      return { captured: concatBytes(chunks), status };
    };

    const forkPipeline = async (blocks, bg, descriptors) => {
      const run = (own) => runStages(blocks.length, (i, pipes) => {
        const replaced = new Map();
        if (pipes.stdin) replaced.set(0, pipes.stdin);
        if (pipes.stdout) replaced.set(1, pipes.stdout);
        return runForkChild(blocks[i], own, descriptors, replaced, { background: Boolean(bg), signal: pipes.signal });
      });
      if (bg) {
        void run(withoutKeyboard(streams));
        return 0;
      }
      // All stages get the keys from the same queue.
      return withStreams((own) => run(own.map((stream) => ({ ...stream, fromTerminal: false }))));
    };

    return {
      spawn,
      spawnPipeline,
      spawnRedirect,
      forkRun,
      forkCapture,
      forkPipeline,
    };
  }

  _terminalStream() {
    return {
      ...EMPTY_STREAM,
      isTty: true,
      read: () => this._controllingTerminal.read(),
      waitReadable: (ms) => this._controllingTerminal.readable(ms),
      write: (b) => this._controllingTerminal.write(b),
    };
  }

  /** Takes what was typed while the last command ran as input for this prompt. */
  _replayTypeAhead() {
    if (!this._typeAhead || this._activeCapture || this._pendingCommandQueue.length > 0) return;
    const typed = this._typeAhead;
    this._typeAhead = '';
    // Stops at the first Enter: the rest goes back into `_typeAhead` until the next prompt.
    this.handleInput(typed);
  }

  // ── Interactive Keyboard Input (Ghostty `onData`) ─────────────────────────

  handleInput(data) {
    if (!data || this._disposed || this._exited) return;
    const rawBytes = typeof data === 'string' ? enc.encode(data) : data;

    // Foreground applet or raw TUI owns keystrokes via the LineDiscipline
    if (!this._ld.canonical || this._currentSink !== this._ashQueue) {
      this._ld.write(rawBytes);
      return;
    }

    const str = typeof data === 'string' ? data : dec.decode(data);
    let i = 0;
    while (i < str.length) {
      if (!this._atPrompt && !this._escBuf && !'\x03\x0c'.includes(str[i])) {
        this._typeAhead += str[i++];
        continue;
      }
      if (this._escBuf) {
        this._escBuf += str[i++];
        this._consumeEscapeBuffer();
        continue;
      }

      const code = str.codePointAt(i);
      const ch = String.fromCodePoint(code);
      i += ch.length;

      if (ch === '\x1b') {
        this._escBuf = '\x1b';
        continue;
      }

      // Ctrl-C
      if (code === 0x03) {
        if (!this._atPrompt) {
          this._typeAhead = '';
          this._emitStr('^C\r\n');
          this._interruptForeground();
        } else {
          const wasPs2 = this._promptMode === 'ps2';
          this.cursor = this.line.length;
          this._redrawLine();
          this._emitStr('^C\r\n');
          this._cursorRow = 0;
          this.line = '';
          this.cursor = 0;
          this.historyIdx = -1;
          this._promptMode = 'ps1';
          if (wasPs2 && this._rootSab) {
            // Cancel an in-progress PS2 multi-line continuation inside ash
            raiseSignal(this._rootSab, 2);
            this._atPrompt = false;
            this._promptPainted = false;
            this._ashQueue.push(enc.encode('\n'));
          } else {
            this._paintPrompt();
          }
        }
        continue;
      }

      // Ctrl-L (clear screen)
      if (code === 0x0c) {
        this._emitStr('\x1b[2J\x1b[H');
        this._cursorRow = 0;
        if (this._atPrompt) this._redrawLine();
        continue;
      }

      // Ctrl-D
      if (code === 0x04) {
        if (this.line.length === 0) {
          this._emitStr('\r\n');
          this._ashQueue.eof();
        } else if (this.cursor < this.line.length) {
          this.line = this.line.slice(0, this.cursor) + this.line.slice(this._nextCursor());
          this._redrawLine();
        }
        continue;
      }

      // Enter
      if (ch === '\r' || ch === '\n') {
        const submitted = this.line;
        this._leaveLine();
        this.line = '';
        this.cursor = 0;
        this.historyIdx = -1;
        this.historyDraft = '';
        this._remember(submitted);
        this._atPrompt = false;
        this._awaitsCommand = false;
        this._promptPainted = false;
        this._ashQueue.push(enc.encode(submitted + '\n'));
        continue;
      }

      // Backspace
      if (code === 0x7f || code === 0x08) {
        if (this.cursor > 0) {
          const start = this._previousCursor();
          this.line = this.line.slice(0, start) + this.line.slice(this.cursor);
          this.cursor = start;
          this._redrawLine();
        }
        continue;
      }

      // Tab completion
      if (ch === '\t') {
        void this._handleTabComplete();
        continue;
      }

      // Ctrl-A / E / B / F / K / U / W / Y
      if (code === 0x01) {
        this.cursor = 0;
        this._redrawLine();
      } else if (code === 0x05) {
        this.cursor = this.line.length;
        this._redrawLine();
      } else if (code === 0x02) {
        if (this.cursor > 0) { this.cursor = this._previousCursor(); this._redrawLine(); }
      } else if (code === 0x06) {
        if (this.cursor < this.line.length) { this.cursor = this._nextCursor(); this._redrawLine(); }
      } else if (code === 0x0b) {
        this._killBuf = this.line.slice(this.cursor);
        this.line = this.line.slice(0, this.cursor);
        this._redrawLine();
      } else if (code === 0x15) {
        this._killBuf = this.line.slice(0, this.cursor);
        this.line = this.line.slice(this.cursor);
        this.cursor = 0;
        this._redrawLine();
      } else if (code === 0x17) {
        const before = this.line.slice(0, this.cursor);
        const after = this.line.slice(this.cursor);
        const trimmedEnd = before.replace(/\s+$/, '');
        const cutIdx = trimmedEnd.lastIndexOf(' ') + 1;
        this._killBuf = before.slice(cutIdx);
        this.line = before.slice(0, cutIdx) + after;
        this.cursor = cutIdx;
        this._redrawLine();
      } else if (code === 0x19) {
        if (this._killBuf) {
          this.line = this.line.slice(0, this.cursor) + this._killBuf + this.line.slice(this.cursor);
          this.cursor += this._killBuf.length;
          this._redrawLine();
        }
      } else if (code >= 0x20) {
        this.line = this.line.slice(0, this.cursor) + ch + this.line.slice(this.cursor);
        this.cursor += ch.length;
        this._redrawLine();
      }
    }
  }

  /** Where the character before the cursor begins. An emoji is two UTF-16 units. */
  _previousCursor() {
    const isPair = this.cursor > 1 && this.line.codePointAt(this.cursor - 2) > 0xffff;
    return this.cursor - (isPair ? 2 : 1);
  }

  /** Where the character at the cursor ends. */
  _nextCursor() {
    return this.cursor + (this.line.codePointAt(this.cursor) > 0xffff ? 2 : 1);
  }

  _consumeEscapeBuffer() {
    const buf = this._escBuf;
    if (buf.startsWith('\x1b[')) {
      if (buf.length < 3) return;
      const last = buf.charCodeAt(buf.length - 1);
      if (last < 0x40 || last > 0x7e) {
        if (buf.length > 16) this._escBuf = '';
        return;
      }
      this._escBuf = '';
      if (!this._atPrompt) return;
      if (buf === '\x1b[A') this._historyUp();
      else if (buf === '\x1b[B') this._historyDown();
      else if (buf === '\x1b[C' && this.cursor < this.line.length) {
        this.cursor = this._nextCursor();
        this._redrawLine();
      } else if (buf === '\x1b[D' && this.cursor > 0) {
        this.cursor = this._previousCursor();
        this._redrawLine();
      } else if (buf === '\x1b[H' || buf === '\x1b[1~') {
        this.cursor = 0;
        this._redrawLine();
      } else if (buf === '\x1b[F' || buf === '\x1b[4~') {
        this.cursor = this.line.length;
        this._redrawLine();
      } else if (buf === '\x1b[3~' && this.cursor < this.line.length) {
        this.line = this.line.slice(0, this.cursor) + this.line.slice(this._nextCursor());
        this._redrawLine();
      }
      return;
    }

    if (buf.startsWith('\x1bO')) {
      if (buf.length < 3) return;
      this._escBuf = '';
      if (!this._atPrompt) return;
      if (buf === '\x1bOH') { this.cursor = 0; this._redrawLine(); }
      else if (buf === '\x1bOF') { this.cursor = this.line.length; this._redrawLine(); }
      else if (buf === '\x1bOA') this._historyUp();
      else if (buf === '\x1bOB') this._historyDown();
      return;
    }

    if (buf.length >= 2) this._escBuf = '';
  }

  /**
   * Adds a line to the history as it was typed, because a name may end in an escaped space. Lines with a
   * password are left out.
   */
  _remember(line) {
    if (!line.trim() || this.history.at(-1) === line || /--(volume-)?password\b/.test(line)) return;
    this.history.push(line);
    if (this.history.length > 200) this.history.shift();
  }

  _historyUp() {
    if (this.history.length === 0) return;
    if (this.historyIdx === -1) {
      this.historyDraft = this.line;
      this.historyIdx = this.history.length - 1;
    } else if (this.historyIdx > 0) {
      this.historyIdx--;
    }
    this.line = this.history[this.historyIdx];
    this.cursor = this.line.length;
    this._redrawLine();
  }

  _historyDown() {
    if (this.historyIdx === -1) return;
    if (this.historyIdx < this.history.length - 1) {
      this.historyIdx++;
      this.line = this.history[this.historyIdx];
    } else {
      this.historyIdx = -1;
      this.line = this.historyDraft;
    }
    this.cursor = this.line.length;
    this._redrawLine();
  }

  async _handleTabComplete() {
    const { line, cursor } = this;
    const before = line.slice(0, cursor);
    const after = line.slice(cursor);
    const { start, value: partial } = lastShellWord(before);
    const prefixBeforeToken = before.slice(0, start);
    // Only the words of the command that the cursor is in.
    const command = prefixBeforeToken.split(/[;|&()]/).at(-1);
    const prevWords = command.trim().split(/\s+/).filter(Boolean);

    const candidates = await this._getCompletions(prevWords, partial);
    if (candidates.length === 0) return;
    // The user went on typing, or submitted the line, while a server was asked.
    if (!this._atPrompt || this.line !== line || this.cursor !== cursor) return;

    const complete = (replacement) => {
      this.line = prefixBeforeToken + replacement + after;
      this.cursor = prefixBeforeToken.length + replacement.length;
      this._redrawLine();
    };

    if (candidates.length === 1) {
      const chosen = candidates[0];
      complete(chosen.isDir ? quoteTyped(chosen.value) : `${quoteTyped(chosen.value)} `);
      return;
    }

    const common = commonPrefix(candidates.map((c) => c.value));
    if (common.length > partial.length) {
      complete(quoteTyped(common));
    } else {
      this._leaveLine();
      this._emitStr(candidates.map((c) => c.display || c.value).join('  ') + '\r\n');
      this._redrawLine();
    }
  }

  async _getCompletions(prevWords, partial) {
    if (prevWords.length === 0 && !partial.includes('/')) {
      const allCmds = Array.from(new Set([
        ...HOST_COMMANDS,
        ...ASH_BUILTINS,
        ...(this._assets?.applets || []),
      ])).sort();
      return allCmds
        .filter((c) => c.startsWith(partial))
        .map((c) => ({ value: c, display: c, isDir: false }));
    }

    if (prevWords[0] === 'aft') {
      if (prevWords.length === 1) {
        return AFT_SUBCOMMANDS.root
          .filter((s) => s.startsWith(partial))
          .map((s) => ({ value: s, display: s, isDir: false }));
      }
      if (prevWords.length === 2 && AFT_SUBCOMMANDS[prevWords[1]]) {
        return AFT_SUBCOMMANDS[prevWords[1]]
          .filter((s) => s.startsWith(partial))
          .map((s) => ({ value: s, display: s, isDir: false }));
      }
    }

    const lastSlash = partial.lastIndexOf('/');
    const dirPart = lastSlash >= 0 ? partial.slice(0, lastSlash + 1) : '';
    const basePrefix = lastSlash >= 0 ? partial.slice(lastSlash + 1) : partial;
    const searchDir = dirPart
      ? normalizePath(dirPart, this.cwd, this.home)
      : this.cwd;

    try {
      const entries = await this.yorefs.readdir(searchDir);
      return entries
        .filter((e) => e.name.toLowerCase().startsWith(basePrefix.toLowerCase()))
        .map((e) => {
          const suffix = e.type === 'dir' ? '/' : '';
          return {
            value: `${dirPart}${e.name}${suffix}`,
            display: `${e.name}${suffix}`,
            isDir: e.type === 'dir',
          };
        });
    } catch {
      return [];
    }
  }

  // ── Programmatic Command Execution (for `openAtPath` & E2E/unit tests) ───

  /**
   * Executes a POSIX command line inside the live BusyBox `ash` session, echoing
   * it to Ghostty and resolving `{ exitCode, stdout, stderr }` as soon as `ash`
   * returns to its PS1 prompt.
   */
  async runInteractiveCommand(line, { silent = false } = {}) {
    await this.start();
    if (this._exited) return { ...SHELL_EXITED };
    // Keeps white space at the end: it may belong to a name, as in `cat Icon\ `.
    const command = String(line ?? '').replace(/^\s+|[\r\n]+$/g, '');
    if (!command) return { exitCode: 0, stdout: '', stderr: '' };

    return new Promise((resolve) => {
      this._pendingCommandQueue.push({ line: command, silent, resolve });
      this._drainPendingCommands();
    });
  }

  /**
   * Alias for `runInteractiveCommand(line, { silent: !printOutput })` for test ergonomics.
   */
  async executeLine(line, { printOutput = true } = {}) {
    return this.runInteractiveCommand(line, { silent: !printOutput });
  }

  /** Runs the command that waits longest, once the shell is done with what it runs now. */
  _drainPendingCommands() {
    if (!this._awaitsCommand || this._activeCapture || this._pendingCommandQueue.length === 0) return;
    const next = this._pendingCommandQueue.shift();
    const cap = {
      stdoutChunks: [],
      stderrChunks: [],
      silent: Boolean(next.silent),
      resolve: next.resolve,
    };
    this._activeCapture = cap;

    this.line = '';
    this.cursor = 0;
    if (!cap.silent) {
      if (!this._promptPainted) this._paintPrompt();
      this._emitStr(`${next.line}\r\n`);
    }
    this._remember(next.line);
    this._atPrompt = false;
    this._awaitsCommand = false;
    this._promptPainted = false;
    this._ashQueue.push(enc.encode(next.line + '\n'));
  }

  dispose() {
    if (this._disposed) return;
    this._disposed = true;
    this._ashQueue.eof();
    void this._vfsAdapter.dispose();
    for (const ac of Array.from(this._fgAborters)) {
      try { ac.abort(); } catch {}
    }
    this._fgAborters.clear();
    for (const w of Array.from(this._childWorkers)) {
      try { w.terminate(); } catch {}
    }
    this._childWorkers.clear();
    try { this._rootWorker?.terminate(); } catch {}
    this._rootWorker = null;
  }
}
