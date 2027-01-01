// terminal-host.mjs
// Ghostty (`ghostty-web` libghostty-vt WASM) Terminal window adapter for the
// AfterTalk `/demo/` web desktop.
//
// Follows Yore's `ghostty-terminal.ts` integration pattern:
// - Single cached `init()` loading vendored `./vendor/ghostty/ghostty-vt.wasm`
// - `FitAddon` + `ResizeObserver` dynamic cell fitting on window resize
// - Full keyboard support (arrows, Backspace, Tab, Ctrl-C, Ctrl-L, clipboard copy/paste)
// - Live Light & Dark Mac OS 9 Platinum ANSI color themes
// - Strict keyboard event isolation so focused Terminal keystrokes never leak to ImGui or emulators

import { FitAddon, Terminal, init } from './vendor/ghostty/ghostty.mjs';
import { BusyBoxShell, shellQuote } from './busybox-shell.mjs';

const MONO_FONT_STACK = '"Monaco", "Menlo", "SF Mono", "JetBrains Mono", "Consolas", "Liberation Mono", monospace';
const TERMINAL_FONT_SIZE = 12;

const textEncoder = new TextEncoder();

let ghosttyInitPromise = null;
function ensureGhosttyInit() {
  if (!ghosttyInitPromise) {
    ghosttyInitPromise = init();
  }
  return ghosttyInitPromise;
}

/**
 * Returns crisp, high-contrast ANSI terminal color palettes tuned for
 * Mac OS 9 Light Platinum and Dark Platinum surfaces.
 */
export function getPlatinumTerminalTheme(isDark) {
  if (isDark) {
    return {
      background: '#16161f',
      foreground: '#ececf4',
      cursor: '#8888dd',
      cursorAccent: '#16161f',
      selectionBackground: '#444477',
      selectionForeground: '#ffffff',
      black: '#242432',
      red: '#ff6b6b',
      green: '#6be088',
      yellow: '#f0c65d',
      blue: '#7da8ff',
      magenta: '#d28eff',
      cyan: '#5cd4e6',
      white: '#dcdce6',
      brightBlack: '#6c6c82',
      brightRed: '#ff8a8a',
      brightGreen: '#8cf0a5',
      brightYellow: '#fae088',
      brightBlue: '#a3c2ff',
      brightMagenta: '#e3b0ff',
      brightCyan: '#8ee6f2',
      brightWhite: '#ffffff',
    };
  }
  return {
    background: '#ffffff',
    foreground: '#14141c',
    cursor: '#333366',
    cursorAccent: '#ffffff',
    selectionBackground: '#333366',
    selectionForeground: '#ffffff',
    black: '#14141c',
    red: '#b81d24',
    green: '#187534',
    yellow: '#8a5d00',
    blue: '#264699',
    magenta: '#7a2b8f',
    cyan: '#0f6f80',
    white: '#d8d8e0',
    brightBlack: '#5a5a6e',
    brightRed: '#d62f37',
    brightGreen: '#209142',
    brightYellow: '#ab7600',
    brightBlue: '#335cc2',
    brightMagenta: '#9638b0',
    brightCyan: '#14889c',
    brightWhite: '#f4f4f8',
  };
}

/**
 * Mounts a live Ghostty (`ghostty-web`) terminal + `AfterTalkShell` inside `surfaceEl`.
 *
 * @param {object} opts
 * @param {HTMLElement} opts.surfaceEl
 * @param {import('./yorefs.mjs').YoreFS} opts.yorefs
 * @param {(name: string, args: object, opts?: object) => Promise<object>} opts.callMCPTool
 * @param {() => object|null} [opts.getStatus]
 * @param {() => object|null} [opts.getSwitchSnapshot]
 * @param {() => object|null} [opts.getVNetSnapshot]
 * @param {boolean} [opts.isDark=false]
 * @param {(cwd: string) => void} [opts.onCwdChange]
 * @param {string} [opts.initialCwd='/home/aftertalk']
 */
export async function createGhosttyTerminalHost({
  surfaceEl,
  yorefs,
  callMCPTool,
  getStatus = null,
  getSwitchSnapshot = null,
  getVNetSnapshot = null,
  isDark = false,
  onCwdChange = null,
  initialCwd = '/home/aftertalk',
}) {
  await ensureGhosttyInit();

  const term = new Terminal({
    fontFamily: MONO_FONT_STACK,
    fontSize: TERMINAL_FONT_SIZE,
    cursorBlink: true,
    theme: getPlatinumTerminalTheme(isDark),
    scrollback: 2000,
    scrollbar: false,
    preserveScrollOnWrite: true,
  });

  const fitAddon = new FitAddon();
  term.loadAddon(fitAddon);

  // Override proposeDimensions so Ghostty fills the full surface width cleanly
  // without reserving an unused 15px scrollbar gutter (matching Yore's `ghostty-terminal.ts`).
  const originalPropose = fitAddon.proposeDimensions.bind(fitAddon);
  fitAddon.proposeDimensions = () => {
    const renderer = term.renderer;
    const metrics = renderer?.getMetrics?.();
    if (!metrics?.width || !metrics?.height || !surfaceEl.clientWidth || !surfaceEl.clientHeight) {
      return originalPropose();
    }
    const style = window.getComputedStyle(surfaceEl);
    const padX = (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0);
    const padY = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
    const availW = Math.max(16, surfaceEl.clientWidth - padX);
    const availH = Math.max(16, surfaceEl.clientHeight - padY);
    return {
      cols: Math.max(2, Math.floor(availW / metrics.width)),
      rows: Math.max(1, Math.floor(availH / metrics.height)),
    };
  };

  let darkMode = Boolean(isDark);
  const syncSurfaceBg = () => {
    const theme = getPlatinumTerminalTheme(darkMode);
    surfaceEl.style.backgroundColor = theme.background;
  };
  syncSurfaceBg();

  term.open(surfaceEl);

  const safeFit = () => {
    if (!surfaceEl.clientWidth || !surfaceEl.clientHeight) return;
    try {
      fitAddon.fit();
    } catch {
      /* layout pending */
    }
  };
  safeFit();
  requestAnimationFrame(safeFit);

  const resizeObserver = new ResizeObserver(() => {
    safeFit();
  });
  resizeObserver.observe(surfaceEl);

  // Byte-stream write wrapper ensuring zero-length writes never hit Ghostty's ring buffer
  // and normalizing bare LF -> CRLF cleanly.
  let prevByte = 0;
  function writeToGhostty(str) {
    if (!str) return;
    const raw = typeof str === 'string' ? textEncoder.encode(str) : str;
    if (raw.byteLength === 0) return;
    const out = new Uint8Array(raw.byteLength * 2);
    let j = 0;
    for (let i = 0; i < raw.byteLength; i++) {
      const b = raw[i];
      if (b === 0x0a && prevByte !== 0x0d) out[j++] = 0x0d;
      out[j++] = b;
      prevByte = b;
    }
    term.write(out.subarray(0, j));
  }

  const shell = new BusyBoxShell({
    yorefs,
    write: writeToGhostty,
    callMCPTool,
    getStatus,
    getSwitchSnapshot,
    getVNetSnapshot,
    onCwdChange,
    initialCwd,
    winsize: { cols: term.cols || 80, rows: term.rows || 24 },
  });

  term.onResize?.(({ cols, rows }) => {
    shell.resize(cols, rows);
  });

  // ghostty-web INVERTS xterm's custom-key-handler contract:
  // returning `true` swallows the key; returning `false` lets Ghostty process it normally.
  term.attachCustomKeyEventHandler((e) => {
    if (e.type !== 'keydown') return false;
    const isMeta = e.metaKey && !e.ctrlKey && !e.altKey;
    const isCtrlShift = e.ctrlKey && e.shiftKey && !e.metaKey && !e.altKey;
    const keyLower = (e.key || '').toLowerCase();

    // Clipboard Copy: Cmd+C (when text selected) or Ctrl+Shift+C
    if ((isMeta || isCtrlShift) && keyLower === 'c') {
      if (term.hasSelection?.()) {
        const selected = term.getSelection?.() || '';
        if (selected) {
          navigator.clipboard?.writeText?.(selected).catch(() => {});
          term.clearSelection?.();
          return true;
        }
      }
      if (isMeta) return true; // Avoid typing 'c' on macOS Cmd+C with empty selection
      return false;
    }

    // Clipboard Paste: Cmd+V or Ctrl+Shift+V
    if ((isMeta || isCtrlShift) && keyLower === 'v') {
      navigator.clipboard?.readText?.()
        .then((text) => {
          if (text) shell.handleInput(text.replace(/\r?\n/g, '\r'));
        })
        .catch(() => {});
      return true;
    }

    // Clear Screen: Cmd+K
    if (isMeta && keyLower === 'k') {
      shell.handleInput('\x0c');
      return true;
    }

    return false;
  });

  term.onData((data) => {
    shell.handleInput(data);
  });

  // Stop keyboard events bubbling out of the focused Terminal surface to window-level
  // AfterTalk ImGui or Classic Mac emulator key listeners.
  const stopKeyLeak = (e) => {
    if (e.key === 'Escape') return; // allow desktop popups to dismiss cleanly if open
    e.stopPropagation();
  };
  surfaceEl.addEventListener('keydown', stopKeyLeak);
  surfaceEl.addEventListener('keyup', stopKeyLeak);

  // Boot real BusyBox `ash` (`sh.wasm`) worker and print the 1-line welcome banner + prompt
  await shell.start();

  function getScreenText() {
    const active = term.buffer?.active;
    if (!active || typeof active.getLine !== 'function') {
      return shell.getTranscriptText();
    }
    const lines = [];
    const total = active.length || 0;
    for (let i = 0; i < total; i++) {
      const line = active.getLine(i);
      if (!line) continue;
      lines.push(line.translateToString(true));
    }
    while (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
    return lines.join('\n');
  }

  return {
    term,
    shell,
    /** Whether the shell has ended, so that this Terminal can't run anything more. */
    get hasExited() {
      return shell.hasExited;
    },
    focus() {
      term.focus();
    },
    fit: safeFit,
    setDarkMode(isDarkNext) {
      darkMode = Boolean(isDarkNext);
      term.options.theme = getPlatinumTerminalTheme(darkMode);
      syncSurfaceBg();
    },
    async runCommand(line) {
      return shell.runInteractiveCommand(line);
    },
    async openAtPath(absPath) {
      await shell.runInteractiveCommand(`cd ${shellQuote(String(absPath))} && ls -la`);
      term.focus();
    },
    getScreenText,
    getTranscript() {
      return shell.getTranscriptText();
    },
    getCwd() {
      return shell.cwd;
    },
    getDimensions() {
      return { cols: term.cols, rows: term.rows };
    },
    dispose() {
      surfaceEl.removeEventListener('keydown', stopKeyLeak);
      surfaceEl.removeEventListener('keyup', stopKeyLeak);
      try { shell.dispose(); } catch {}
      try { resizeObserver.disconnect(); } catch {}
      try { fitAddon.dispose(); } catch {}
      try { term.dispose(); } catch {}
    },
  };
}
