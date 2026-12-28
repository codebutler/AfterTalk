// terminal-shell.mjs
// Interactive POSIX-style shell running inside the AfterTalk `/demo/` Ghostty Terminal.
//
// Features:
// - Proper state-machine shell tokenizer & pipeline parser (quotes, escapes, `|`, `>`, `>>`)
// - Interactive VT line editing (Left/Right/Home/End/Backspace/Delete/Ctrl-A/E/U/K/W/C/L)
// - Command history (Up/Down) with draft preservation
// - Async Tab completion for commands, `aft` subcommands, and YoreFS paths (`/Volumes/...`)
// - Built-in POSIX commands across local persisted WASI VFS + live mounted AFP volumes:
//   ls, cd, pwd, cat, head, tail, stat, cp, mv, rm, mkdir, touch, echo, grep,
//   mount, umount, clear, help, aft

import { AFT_SUBCOMMANDS, runAftCommand } from './aft-cli.mjs';
import { basename, dirname, joinPath, normalizePath } from './yorefs.mjs';

export const WELCOME_BANNER =
  "AfterTalk Shell — run 'aft help' to explore AppleTalk & AFP commands.";

export const BUILTIN_COMMANDS = [
  'aft',
  'ls',
  'cd',
  'pwd',
  'cat',
  'head',
  'tail',
  'stat',
  'cp',
  'mv',
  'rm',
  'mkdir',
  'touch',
  'echo',
  'grep',
  'mount',
  'umount',
  'clear',
  'help',
];

const textDecoder = new TextDecoder();
const strictUtf8Decoder = new TextDecoder('utf-8', { fatal: true });

// Standard Apple Mac OS Roman 0x80..0xFF mapping (Inside Macintosh: Text, Table 1-4)
const MAC_ROMAN_HIGH = [
  'Ä','Å','Ç','É','Ñ','Ö','Ü','á','à','â','ä','ã','å','ç','é','è',
  'ê','ë','í','ì','î','ï','ñ','ó','ò','ô','ö','õ','ú','ù','û','ü',
  '†','°','¢','£','§','•','¶','ß','®','©','™','´','¨','≠','Æ','Ø',
  '∞','±','≤','≥','¥','µ','∂','∑','∏','π','∫','ª','º','Ω','æ','ø',
  '¿','¡','¬','√','ƒ','≈','∆','«','»','…','\u00a0','À','Ã','Õ','Œ','œ',
  '–','—','“','”','‘','’','÷','◊','ÿ','Ÿ','⁄','€','‹','›','ﬁ','ﬂ',
  '‡','·','‚','„','‰','Â','Ê','Á','Ë','È','Í','Î','Ï','Ì','Ó','Ô',
  '\uf8ff','Ò','Ú','Û','Ù','ı','ˆ','˜','¯','˘','˙','˚','¸','˝','˛','ˇ',
];

function decodeDisplayText(bytes) {
  let str;
  try {
    str = strictUtf8Decoder.decode(bytes);
  } catch {
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      out += b < 0x80 ? String.fromCharCode(b) : MAC_ROMAN_HIGH[b - 0x80];
    }
    str = out;
  }
  // Classic Mac OS TEXT files use bare CR (`\r`) line endings; normalize to LF for POSIX display.
  return str.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
}

/**
 * State-machine tokenizer for shell command lines.
 * Supports single quotes, double quotes with `\"` / `\\`, backslash escaping,
 * pipe `|`, and output redirection `>` / `>>`.
 *
 * @param {string} line
 * @returns {Array<{ kind: 'word'|'pipe'|'redir_out'|'redir_append', value: string }>}
 */
export function tokenizeCommandLine(line) {
  const tokens = [];
  const s = String(line ?? '');
  let i = 0;

  while (i < s.length) {
    const ch = s[i];
    if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n') {
      i++;
      continue;
    }
    if (ch === '#') {
      break; // comment to EOL
    }
    if (ch === '|') {
      tokens.push({ kind: 'pipe', value: '|' });
      i++;
      continue;
    }
    if (ch === '>') {
      if (s[i + 1] === '>') {
        tokens.push({ kind: 'redir_append', value: '>>' });
        i += 2;
      } else {
        tokens.push({ kind: 'redir_out', value: '>' });
        i++;
      }
      continue;
    }

    let word = '';
    while (i < s.length) {
      const c = s[i];
      if (c === ' ' || c === '\t' || c === '\r' || c === '\n' || c === '|' || c === '>') {
        break;
      }
      if (c === "'") {
        i++;
        while (i < s.length && s[i] !== "'") {
          word += s[i++];
        }
        if (i >= s.length) throw new Error('Unterminated single quote');
        i++; // closing '
      } else if (c === '"') {
        i++;
        while (i < s.length && s[i] !== '"') {
          if (s[i] === '\\' && i + 1 < s.length) {
            const next = s[i + 1];
            if (next === '"' || next === '\\' || next === '$') {
              word += next;
              i += 2;
              continue;
            }
            if (next === 'n') {
              word += '\n';
              i += 2;
              continue;
            }
            if (next === 't') {
              word += '\t';
              i += 2;
              continue;
            }
          }
          word += s[i++];
        }
        if (i >= s.length) throw new Error('Unterminated double quote');
        i++; // closing "
      } else if (c === '\\' && i + 1 < s.length) {
        word += s[i + 1];
        i += 2;
      } else {
        word += c;
        i++;
      }
    }
    tokens.push({ kind: 'word', value: word });
  }

  return tokens;
}

/**
 * Parses tokenized command line into a pipeline of stages with optional final redirection.
 *
 * @param {string} line
 * @returns {{ stages: Array<{ argv: string[] }>, redirect: { mode: 'write'|'append', target: string } | null }}
 */
export function parsePipeline(line) {
  const tokens = tokenizeCommandLine(line);
  if (tokens.length === 0) return { stages: [], redirect: null };

  const stages = [];
  let current = [];
  let redirect = null;

  for (let i = 0; i < tokens.length; i++) {
    const tok = tokens[i];
    if (tok.kind === 'pipe') {
      if (current.length === 0) throw new Error("Syntax error near unexpected token '|'");
      if (redirect) throw new Error('Output redirection is only supported on the final stage of a pipeline.');
      stages.push({ argv: current });
      current = [];
      continue;
    }
    if (tok.kind === 'redir_out' || tok.kind === 'redir_append') {
      const next = tokens[i + 1];
      if (!next || next.kind !== 'word') {
        throw new Error(`Syntax error: expected file path after '${tok.value}'`);
      }
      redirect = { mode: tok.kind === 'redir_append' ? 'append' : 'write', target: next.value };
      i++;
      continue;
    }
    current.push(tok.value);
  }

  if (current.length === 0) {
    throw new Error('Syntax error: incomplete command pipeline');
  }
  stages.push({ argv: current });
  return { stages, redirect };
}

function quoteIfNeeded(str) {
  if (!/[\s'"\\|>]/.test(str)) return str;
  return `"${str.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
}

function formatSize(n) {
  const num = Number(n || 0);
  if (num < 1024) return `${num}B`;
  if (num < 1024 * 1024) return `${(num / 1024).toFixed(1)}K`;
  if (num < 1024 * 1024 * 1024) return `${(num / (1024 * 1024)).toFixed(1)}M`;
  return `${(num / (1024 * 1024 * 1024)).toFixed(1)}G`;
}

function formatMtime(ms) {
  if (!ms || !Number.isFinite(ms)) return '—               ';
  return new Date(ms).toISOString().replace('T', ' ').slice(0, 16);
}

function padLeft(s, n) {
  const str = String(s);
  return str.length >= n ? str : ' '.repeat(n - str.length) + str;
}

function padRight(s, n) {
  const str = String(s);
  return str.length >= n ? str : str + ' '.repeat(n - str.length);
}

function toCRLF(text) {
  return String(text ?? '').replace(/\r?\n/g, '\r\n');
}

function commonPrefix(list) {
  if (!list.length) return '';
  let prefix = list[0];
  for (let i = 1; i < list.length; i++) {
    while (!list[i].startsWith(prefix) && prefix.length > 0) {
      prefix = prefix.slice(0, -1);
    }
  }
  return prefix;
}

/**
 * Interactive shell controller bound to a `YoreFS` instance, live AfterTalk bridge,
 * and terminal output sink (`write(text)`).
 */
export class AfterTalkShell {
  /**
   * @param {object} opts
   * @param {import('./yorefs.mjs').YoreFS} opts.yorefs
   * @param {(text: string) => void} opts.write
   * @param {() => void} [opts.onClear]
   * @param {(name: string, args: object, opts?: object) => Promise<object>} [opts.callMCPTool]
   * @param {() => object|null} [opts.getStatus]
   * @param {() => object|null} [opts.getSwitchSnapshot]
   * @param {() => object|null} [opts.getVNetSnapshot]
   * @param {() => void} [opts.onCwdChange]
   * @param {string} [opts.initialCwd='/home/aftertalk']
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
  }) {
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
    this.prevCwd = this.cwd;

    this.line = '';
    this.cursor = 0;
    this.history = [];
    this.historyIdx = -1;
    this.historyDraft = '';
    this.busy = false;
    this._escapeBuf = '';
    this._cancelRequested = false;
    this._transcript = [];
  }

  /**
   * Recent plain-text lines emitted to the terminal (helpful for diagnostics & tests).
   */
  getTranscriptText() {
    return this._transcript.join('');
  }

  _emit(str) {
    if (!str) return;
    this._transcript.push(str);
    if (this._transcript.length > 4000) {
      this._transcript.splice(0, this._transcript.length - 3000);
    }
    this.write(str);
  }

  formatPrompt() {
    let displayCwd = this.cwd;
    if (displayCwd === this.home) displayCwd = '~';
    else if (displayCwd.startsWith(this.home + '/')) displayCwd = '~' + displayCwd.slice(this.home.length);
    return `\x1b[1;34maftertalk\x1b[0m:\x1b[36m${displayCwd}\x1b[0m$ `;
  }

  start() {
    this._emit(`${WELCOME_BANNER}\r\n`);
    this._drawPrompt();
  }

  _drawPrompt() {
    this._emit(this.formatPrompt());
  }

  _redrawLine() {
    this._emit(`\r\x1b[2K${this.formatPrompt()}${this.line}`);
    const back = this.line.length - this.cursor;
    if (back > 0) {
      this._emit(`\x1b[${back}D`);
    }
  }

  /**
   * Feeds raw UTF-8/VT input data from Ghostty's `onData` callback.
   */
  handleInput(data) {
    if (!data) return;
    const str = String(data);
    let i = 0;
    while (i < str.length) {
      if (this._escapeBuf) {
        this._escapeBuf += str[i++];
        if (this._consumeEscapeBuffer()) continue;
        continue;
      }

      const ch = str[i++];
      const code = ch.charCodeAt(0);

      if (ch === '\x1b') {
        this._escapeBuf = '\x1b';
        continue;
      }

      // Ctrl-C
      if (code === 0x03) {
        if (this.busy) {
          this._cancelRequested = true;
          this._emit('^C\r\n');
        } else {
          this.line = '';
          this.cursor = 0;
          this.historyIdx = -1;
          this._emit('^C\r\n');
          this._drawPrompt();
        }
        continue;
      }

      // Ctrl-L (clear screen)
      if (code === 0x0c) {
        this._emit('\x1b[2J\x1b[H');
        if (!this.busy) {
          this._redrawLine();
        }
        continue;
      }

      if (this.busy) continue;

      // Enter (\r or \n)
      if (ch === '\r' || ch === '\n') {
        const submitted = this.line;
        this.line = '';
        this.cursor = 0;
        this.historyIdx = -1;
        this.historyDraft = '';
        this._emit('\r\n');
        void this._submitLine(submitted);
        continue;
      }

      // Backspace (0x7f or 0x08)
      if (code === 0x7f || code === 0x08) {
        if (this.cursor > 0) {
          this.line = this.line.slice(0, this.cursor - 1) + this.line.slice(this.cursor);
          this.cursor--;
          this._redrawLine();
        }
        continue;
      }

      // Tab completion
      if (ch === '\t') {
        void this._handleTabComplete();
        continue;
      }

      // Ctrl-A (Home)
      if (code === 0x01) {
        this.cursor = 0;
        this._redrawLine();
        continue;
      }

      // Ctrl-E (End)
      if (code === 0x05) {
        this.cursor = this.line.length;
        this._redrawLine();
        continue;
      }

      // Ctrl-U (kill to start)
      if (code === 0x15) {
        this.line = this.line.slice(this.cursor);
        this.cursor = 0;
        this._redrawLine();
        continue;
      }

      // Ctrl-K (kill to end)
      if (code === 0x0b) {
        this.line = this.line.slice(0, this.cursor);
        this._redrawLine();
        continue;
      }

      // Ctrl-W (delete previous word)
      if (code === 0x17) {
        const before = this.line.slice(0, this.cursor);
        const after = this.line.slice(this.cursor);
        const trimmedEnd = before.replace(/\s+$/, '');
        const cutIdx = trimmedEnd.lastIndexOf(' ') + 1;
        this.line = before.slice(0, cutIdx) + after;
        this.cursor = cutIdx;
        this._redrawLine();
        continue;
      }

      // Printable character
      if (code >= 0x20) {
        this.line = this.line.slice(0, this.cursor) + ch + this.line.slice(this.cursor);
        this.cursor++;
        this._redrawLine();
      }
    }
  }

  _consumeEscapeBuffer() {
    const buf = this._escapeBuf;
    // Complete CSI sequences: ESC [ ... <final byte 0x40..0x7E>
    if (buf.startsWith('\x1b[')) {
      if (buf.length < 3) return false;
      const last = buf.charCodeAt(buf.length - 1);
      if (last < 0x40 || last > 0x7e) {
        if (buf.length > 16) this._escapeBuf = '';
        return false;
      }
      this._escapeBuf = '';
      if (this.busy) return true;
      if (buf === '\x1b[A') this._historyUp();
      else if (buf === '\x1b[B') this._historyDown();
      else if (buf === '\x1b[C') {
        if (this.cursor < this.line.length) {
          this.cursor++;
          this._redrawLine();
        }
      } else if (buf === '\x1b[D') {
        if (this.cursor > 0) {
          this.cursor--;
          this._redrawLine();
        }
      } else if (buf === '\x1b[H' || buf === '\x1b[1~') {
        this.cursor = 0;
        this._redrawLine();
      } else if (buf === '\x1b[F' || buf === '\x1b[4~') {
        this.cursor = this.line.length;
        this._redrawLine();
      } else if (buf === '\x1b[3~') {
        // Delete key
        if (this.cursor < this.line.length) {
          this.line = this.line.slice(0, this.cursor) + this.line.slice(this.cursor + 1);
          this._redrawLine();
        }
      }
      return true;
    }

    // SS3 sequences: ESC O H (Home) / ESC O F (End) / arrows
    if (buf.startsWith('\x1bO')) {
      if (buf.length < 3) return false;
      this._escapeBuf = '';
      if (this.busy) return true;
      if (buf === '\x1bOH') {
        this.cursor = 0;
        this._redrawLine();
      } else if (buf === '\x1bOF') {
        this.cursor = this.line.length;
        this._redrawLine();
      } else if (buf === '\x1bOA') {
        this._historyUp();
      } else if (buf === '\x1bOB') {
        this._historyDown();
      }
      return true;
    }

    if (buf.length >= 2) {
      this._escapeBuf = '';
    }
    return true;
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
    const before = this.line.slice(0, this.cursor);
    const after = this.line.slice(this.cursor);

    // Find start of current word (respecting simple quotes)
    let tokenStart = before.length;
    let inQuote = null;
    for (let i = 0; i < before.length; i++) {
      const ch = before[i];
      if (!inQuote && (ch === ' ' || ch === '\t')) {
        tokenStart = i + 1;
      } else if (!inQuote && (ch === '"' || ch === "'")) {
        inQuote = ch;
      } else if (inQuote && ch === inQuote) {
        inQuote = null;
      }
    }
    if (tokenStart > before.length) tokenStart = before.length;

    const rawPartial = before.slice(tokenStart);
    const partial = rawPartial.replace(/^["']/, '');
    const prefixBeforeToken = before.slice(0, tokenStart);

    let prevWords = [];
    try {
      prevWords = tokenizeCommandLine(prefixBeforeToken)
        .filter((t) => t.kind === 'word')
        .map((t) => t.value);
    } catch {
      prevWords = prefixBeforeToken.trim().split(/\s+/).filter(Boolean);
    }

    const candidates = await this._getCompletions(prevWords, partial);
    if (candidates.length === 0) return;

    if (candidates.length === 1) {
      const chosen = candidates[0];
      const replacement = chosen.isDir
        ? `${quoteIfNeeded(chosen.value)}`
        : `${quoteIfNeeded(chosen.value)} `;
      this.line = prefixBeforeToken + replacement + after;
      this.cursor = prefixBeforeToken.length + replacement.length;
      this._redrawLine();
      return;
    }

    const common = commonPrefix(candidates.map((c) => c.value));
    if (common.length > partial.length) {
      const replacement = quoteIfNeeded(common);
      this.line = prefixBeforeToken + replacement + after;
      this.cursor = prefixBeforeToken.length + replacement.length;
      this._redrawLine();
    } else {
      this._emit('\r\n' + candidates.map((c) => c.display || c.value).join('  ') + '\r\n');
      this._redrawLine();
    }
  }

  async _getCompletions(prevWords, partial) {
    // 1. First word: command completion
    if (prevWords.length === 0) {
      return BUILTIN_COMMANDS
        .filter((c) => c.startsWith(partial))
        .map((c) => ({ value: c, display: c, isDir: false }));
    }

    // 2. `aft` subcommands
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

    // 3. YoreFS path completion (works for local paths AND `/Volumes/...` AFP mounts!)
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

  async _submitLine(rawLine) {
    const trimmed = rawLine.trim();
    if (trimmed) {
      if (this.history[this.history.length - 1] !== trimmed) {
        this.history.push(trimmed);
        if (this.history.length > 200) this.history.shift();
      }
      await this.executeLine(trimmed, { echoCommand: false });
    }
    this._drawPrompt();
  }

  /**
   * Programmatically runs a command line as if the user typed it, echoing the
   * command after the current prompt and drawing a fresh prompt when finished.
   */
  async runInteractiveCommand(line) {
    if (this.busy) return { exitCode: 1, stdout: '', stderr: 'Shell is busy.\n' };
    const trimmed = String(line || '').trim();
    this.line = '';
    this.cursor = 0;
    this._emit(`${trimmed}\r\n`);
    if (trimmed) {
      this.history.push(trimmed);
    }
    const res = await this.executeLine(trimmed, { echoCommand: false });
    this._drawPrompt();
    return res;
  }

  /**
   * Executes a single command line (including pipelines and `>` / `>>` redirection)
   * and writes its output to the terminal sink.
   */
  async executeLine(rawLine, { printOutput = true } = {}) {
    const trimmed = String(rawLine || '').trim();
    if (!trimmed) return { exitCode: 0, stdout: '', stderr: '' };

    this.busy = true;
    this._cancelRequested = false;
    try {
      const { stages, redirect } = parsePipeline(trimmed);
      if (stages.length === 0) return { exitCode: 0, stdout: '', stderr: '' };

      let stdin = '';
      let lastRes = { exitCode: 0, stdout: '', stderr: '' };
      let allStderr = '';

      for (let i = 0; i < stages.length; i++) {
        const isLast = i === stages.length - 1;
        const isTTY = isLast && !redirect && stages.length === 1;
        lastRes = await this._runStage(stages[i].argv, { stdin, isTTY });
        if (lastRes.stderr) allStderr += lastRes.stderr;
        stdin = lastRes.stdout || '';
        if (this._cancelRequested) break;
      }

      if (redirect && lastRes.exitCode === 0) {
        const targetPath = normalizePath(redirect.target, this.cwd, this.home);
        if (redirect.mode === 'append') {
          await this.yorefs.appendFile(targetPath, lastRes.stdout || '');
        } else {
          await this.yorefs.writeFile(targetPath, lastRes.stdout || '');
        }
        if (printOutput && allStderr) {
          this._emit(`\x1b[31m${toCRLF(allStderr)}\x1b[0m`);
        }
        return { exitCode: lastRes.exitCode, stdout: '', stderr: allStderr };
      }

      if (printOutput) {
        if (lastRes.stdout) this._emit(toCRLF(lastRes.stdout));
        if (allStderr) this._emit(`\x1b[31m${toCRLF(allStderr)}\x1b[0m`);
      }
      return { exitCode: lastRes.exitCode, stdout: lastRes.stdout || '', stderr: allStderr };
    } catch (err) {
      const msg = `${err?.message || err}\n`;
      if (printOutput) this._emit(`\x1b[31m${toCRLF(msg)}\x1b[0m`);
      return { exitCode: 1, stdout: '', stderr: msg };
    } finally {
      this.busy = false;
    }
  }

  async _runStage(argv, { stdin = '', isTTY = true } = {}) {
    const cmd = argv[0];
    const args = argv.slice(1);
    const out = (text = '') => ({ exitCode: 0, stdout: text, stderr: '' });
    const errOut = (msg) => ({ exitCode: 1, stdout: '', stderr: `${cmd}: ${msg}\n` });

    switch (cmd) {
      case 'aft':
        return runAftCommand(args, {
          yorefs: this.yorefs,
          cwd: this.cwd,
          callMCPTool: this.callMCPTool,
          getStatus: this.getStatus,
          getSwitchSnapshot: this.getSwitchSnapshot,
          getVNetSnapshot: this.getVNetSnapshot,
          isTTY,
        });

      case 'help':
        return out([
          'AfterTalk Shell — Built-in Commands:',
          '  aft <cmd>       Live AppleTalk, AFP, ANA, PPC & YoreFS mount CLI (run: aft help)',
          '  ls [-la] [dir]  List directory contents (local VFS & mounted /Volumes/...)',
          '  cd [dir]        Change current directory (~, -, .., /Volumes/...)',
          '  pwd             Print working directory',
          '  cat [file...]   Print file contents (or stdin)',
          '  head [-n N]     Show first N lines (default 10)',
          '  tail [-n N]     Show last N lines (default 10)',
          '  stat <path>     Show file/directory metadata & Classic Mac Type/Creator',
          '  cp [-r] <a> <b> Copy files/directories (works across local & AFP mounts)',
          '  mv <a> <b>      Move or rename files/directories',
          '  rm [-r] <path>  Remove files or directories',
          '  mkdir [-p] <d>  Create directories',
          '  touch <file>    Create empty file',
          '  echo [-n] ...   Print text (supports > and >> redirection and | pipes)',
          '  grep [-ivn] ... Filter matching lines from files or piped stdin',
          '  mount           List mounted YoreFS AFP volumes',
          '  umount <path>   Unmount a YoreFS volume',
          '  clear           Clear terminal screen',
        ].join('\n') + '\n');

      case 'clear':
        if (this.onClear) this.onClear();
        this._emit('\x1b[2J\x1b[H');
        return out('');

      case 'pwd':
        return out(`${this.cwd}\n`);

      case 'cd': {
        const rawTarget = args[0];
        let target;
        if (!rawTarget) target = this.home;
        else if (rawTarget === '-') target = this.prevCwd;
        else target = normalizePath(rawTarget, this.cwd, this.home);

        const st = await this.yorefs.stat(target);
        if (!st) return errOut(`no such file or directory: ${rawTarget || target}`);
        if (st.type !== 'dir') return errOut(`not a directory: ${rawTarget || target}`);
        this.prevCwd = this.cwd;
        this.cwd = target;
        this.onCwdChange?.(this.cwd);
        return out('');
      }

      case 'ls': {
        let longFmt = false;
        let showAll = false;
        const targets = [];
        for (const a of args) {
          if (a.startsWith('-') && a.length > 1) {
            for (const f of a.slice(1)) {
              if (f === 'l') longFmt = true;
              else if (f === 'a') showAll = true;
              else return errOut(`invalid option -- '${f}'`);
            }
          } else {
            targets.push(a);
          }
        }
        if (targets.length === 0) targets.push('.');

        const sections = [];
        for (const t of targets) {
          const abs = normalizePath(t, this.cwd, this.home);
          const st = await this.yorefs.stat(abs);
          if (!st) return errOut(`cannot access '${t}': No such file or directory`);

          let items;
          if (st.type === 'dir') {
            items = await this.yorefs.readdir(abs);
            if (!showAll) {
              items = items.filter((e) => !e.name.startsWith('.') && !e.isInvisible);
            }
          } else {
            items = [{ ...st, name: t }];
          }

          const lines = [];
          if (targets.length > 1) lines.push(`${t}:`);
          if (longFmt) {
            for (const item of items) {
              const perms = item.type === 'dir'
                ? (item.readOnly ? 'dr-xr-xr-x' : 'drwxr-xr-x')
                : (item.readOnly ? '-r--r--r--' : '-rw-r--r--');
              const sz = padLeft(item.type === 'dir' ? '-' : formatSize(item.size), 7);
              const validType = item.type !== 'dir'
                && item.fileType
                && item.fileType !== '....'
                && item.fileType !== '\0\0\0\0';
              const meta = item.isMount
                ? (isTTY ? ` \x1b[32m[afp://${item.mountMeta?.server}/${item.mountMeta?.volume}]\x1b[0m` : ` [afp://${item.mountMeta?.server}/${item.mountMeta?.volume}]`)
                : (validType ? ` [${item.fileType}/${item.creator || '????'}]` : '');
              const label = item.type === 'dir'
                ? (isTTY ? `\x1b[1;36m${item.name}/\x1b[0m` : `${item.name}/`)
                : item.name;
              lines.push(`${perms}  ${sz}  ${formatMtime(item.mtimeMs)}  ${label}${meta}`);
            }
          } else {
            const labels = items.map((item) => {
              if (item.type === 'dir') {
                return isTTY ? `\x1b[1;36m${item.name}/\x1b[0m` : `${item.name}/`;
              }
              return item.name;
            });
            if (labels.length > 0) lines.push(labels.join('  '));
          }
          sections.push(lines.join('\n'));
        }
        const joined = sections.filter(Boolean).join('\n\n');
        return out(joined ? `${joined}\n` : '');
      }

      case 'cat': {
        if (args.length === 0) return out(stdin);
        let combined = '';
        for (const a of args) {
          const bytes = await this.yorefs.readFile(a, this.cwd);
          combined += decodeDisplayText(bytes);
        }
        if (combined && !combined.endsWith('\n') && isTTY) combined += '\n';
        return out(combined);
      }

      case 'head':
      case 'tail': {
        let count = 10;
        const files = [];
        for (let i = 0; i < args.length; i++) {
          if (args[i] === '-n' && i + 1 < args.length) {
            count = Math.max(0, Number(args[++i]) || 10);
          } else if (args[i].startsWith('-n') && args[i].length > 2) {
            count = Math.max(0, Number(args[i].slice(2)) || 10);
          } else {
            files.push(args[i]);
          }
        }
        let text = stdin;
        if (files.length > 0) {
          const parts = [];
          for (const f of files) {
            parts.push(decodeDisplayText(await this.yorefs.readFile(f, this.cwd)));
          }
          text = parts.join('');
        }
        const lines = text.split(/\r?\n/);
        if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
        const sliced = cmd === 'head' ? lines.slice(0, count) : lines.slice(-count);
        return out(sliced.length > 0 ? sliced.join('\n') + '\n' : '');
      }

      case 'stat': {
        if (args.length === 0) return errOut('missing operand');
        const blocks = [];
        for (const a of args) {
          const st = await this.yorefs.stat(a, this.cwd);
          if (!st) return errOut(`cannot stat '${a}': No such file or directory`);
          const lines = [
            `  Path:  ${st.path}`,
            `  Type:  ${st.type === 'dir' ? 'directory' : 'regular file'}${st.isMount ? ' (mount point)' : ''}`,
            `  Size:  ${st.size} bytes`,
            `  Mount: ${st.mountPath || '/'}${st.readOnly ? ' (read-only)' : ''}`,
          ];
          if (st.fileType || st.creator) {
            lines.push(`  Mac:   Type '${st.fileType || '????'}'  Creator '${st.creator || '????'}'  RsrcFork ${st.resourceForkSize || 0} bytes`);
          }
          if (st.mtimeMs) {
            lines.push(`  MTime: ${new Date(st.mtimeMs).toISOString()}`);
          }
          blocks.push(lines.join('\n'));
        }
        return out(blocks.join('\n\n') + '\n');
      }

      case 'echo': {
        let noNewline = false;
        let idx = 0;
        if (args[0] === '-n') {
          noNewline = true;
          idx = 1;
        }
        const body = args.slice(idx).join(' ');
        return out(noNewline ? body : `${body}\n`);
      }

      case 'mkdir': {
        let recursive = false;
        const dirs = [];
        for (const a of args) {
          if (a === '-p') recursive = true;
          else dirs.push(a);
        }
        if (dirs.length === 0) return errOut('missing operand');
        for (const d of dirs) {
          await this.yorefs.mkdir(d, { recursive }, this.cwd);
        }
        return out('');
      }

      case 'touch': {
        if (args.length === 0) return errOut('missing file operand');
        for (const f of args) {
          const st = await this.yorefs.stat(f, this.cwd);
          if (!st) {
            await this.yorefs.writeFile(f, new Uint8Array(0), this.cwd);
          }
        }
        return out('');
      }

      case 'cp': {
        let recursive = false;
        const paths = [];
        for (const a of args) {
          if (a === '-r' || a === '-R' || a === '-rf') recursive = true;
          else paths.push(a);
        }
        if (paths.length < 2) return errOut('usage: cp [-r] <src> <dst>');
        const dst = paths.pop();
        for (const src of paths) {
          await this.yorefs.cp(src, dst, { recursive }, this.cwd);
        }
        return out('');
      }

      case 'mv': {
        if (args.length < 2) return errOut('usage: mv <src> <dst>');
        const dst = args[args.length - 1];
        for (const src of args.slice(0, -1)) {
          await this.yorefs.mv(src, dst, this.cwd);
        }
        return out('');
      }

      case 'rm': {
        let recursive = false;
        let force = false;
        const paths = [];
        for (const a of args) {
          if (a.startsWith('-') && a.length > 1) {
            for (const f of a.slice(1)) {
              if (f === 'r' || f === 'R') recursive = true;
              else if (f === 'f') force = true;
              else return errOut(`invalid option -- '${f}'`);
            }
          } else {
            paths.push(a);
          }
        }
        if (paths.length === 0) return errOut('missing operand');
        for (const p of paths) {
          try {
            await this.yorefs.rm(p, { recursive }, this.cwd);
          } catch (e) {
            if (!force || e?.code !== 'ENOENT') throw e;
          }
        }
        return out('');
      }

      case 'grep': {
        let ignoreCase = false;
        let invert = false;
        let lineNumbers = false;
        const pos = [];
        for (const a of args) {
          if (a.startsWith('-') && a.length > 1) {
            for (const f of a.slice(1)) {
              if (f === 'i') ignoreCase = true;
              else if (f === 'v') invert = true;
              else if (f === 'n') lineNumbers = true;
              else return errOut(`invalid option -- '${f}'`);
            }
          } else {
            pos.push(a);
          }
        }
        const pattern = pos[0];
        if (!pattern) return errOut('usage: grep [-ivn] <pattern> [file...]');
        const files = pos.slice(1);
        const needle = ignoreCase ? pattern.toLowerCase() : pattern;

        const matchLines = (text, label) => {
          const lines = text.split(/\r?\n/);
          if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
          const matched = [];
          for (let i = 0; i < lines.length; i++) {
            const hay = ignoreCase ? lines[i].toLowerCase() : lines[i];
            const hit = hay.includes(needle);
            if (invert ? !hit : hit) {
              const prefix = (label ? `${label}:` : '') + (lineNumbers ? `${i + 1}:` : '');
              matched.push(`${prefix}${lines[i]}`);
            }
          }
          return matched;
        };

        let results = [];
        if (files.length === 0) {
          results = matchLines(stdin, null);
        } else {
          for (const f of files) {
            const content = decodeDisplayText(await this.yorefs.readFile(f, this.cwd));
            results.push(...matchLines(content, files.length > 1 ? f : null));
          }
        }
        return {
          exitCode: results.length > 0 ? 0 : 1,
          stdout: results.length > 0 ? results.join('\n') + '\n' : '',
          stderr: '',
        };
      }

      case 'mount': {
        const mounts = this.yorefs.listMounts();
        const rows = [
          { src: 'wasi-vfs', target: '/', opts: 'yorefs, persisted' },
        ];
        for (const m of mounts) {
          const src = m.kind === 'afp' ? `afp://${m.server}/${m.volume}` : (m.sourceURL || m.kind);
          const mode = m.readOnly ? 'ro' : 'rw';
          rows.push({ src, target: m.path, opts: `${m.kind}, ${mode}` });
        }
        const colW = Math.max(12, ...rows.map((r) => r.src.length));
        const lines = rows.map((r) => `${padRight(r.src, colW)}  on ${r.target} (${r.opts})`);
        return out(lines.join('\n') + '\n');
      }

      case 'umount': {
        const target = args[0];
        if (!target) return errOut('usage: umount <mountpoint>');
        const abs = normalizePath(target, this.cwd, this.home);
        const removed = await this.yorefs.unmount(abs);
        if (!removed) return errOut(`not mounted: ${abs}`);
        if (this.cwd === abs || this.cwd.startsWith(abs + '/')) {
          this.cwd = this.home;
          this.onCwdChange?.(this.cwd);
        }
        return out(`Unmounted ${abs}\n`);
      }

      default:
        return {
          exitCode: 127,
          stdout: '',
          stderr: `${cmd}: command not found (run 'help' or 'aft help')\n`,
        };
    }
  }
}
