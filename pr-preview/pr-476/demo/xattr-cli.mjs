// xattr-cli.mjs
// macOS-style `xattr` command for the AfterTalk `/demo/` Ghostty Terminal.
//
// Supported forms:
//   xattr [-l] [-x] <path...>               List attribute names (or names + values with -l)
//   xattr -p [-x] <name> <path...>          Print raw or hex (-x) attribute value
//   xattr -w [-x] <name> <value> <path...>  Write UTF-8 or hex (-x) attribute value
//   xattr -d <name> <path...>               Delete attribute
//   xattr -c <path...>                      Clear all attributes

const enc = new TextEncoder();
const strictUtf8 = new TextDecoder('utf-8', { fatal: true });

const USAGE = [
  'usage: xattr [-l] [-x] file [file ...]',
  '       xattr -p [-x] attr_name file [file ...]',
  '       xattr -w [-x] attr_name attr_value file [file ...]',
  '       xattr -d attr_name file [file ...]',
  '       xattr -c file [file ...]',
].join('\n') + '\n';

function isPrintableUtf8(bytes) {
  if (!bytes || bytes.byteLength === 0) return true;
  let text;
  try {
    text = strictUtf8.decode(bytes);
  } catch {
    return false;
  }
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code === 0x09 || code === 0x0a || code === 0x0d) continue;
    if (code < 0x20 || code === 0x7f) return false;
  }
  return true;
}

function formatHexAsciiLines(bytes, { maxInlineBytes = 64, previewBytes = 32 } = {}) {
  const truncated = bytes.byteLength > maxInlineBytes;
  const limit = truncated ? Math.min(bytes.byteLength, previewBytes) : bytes.byteLength;
  const lines = [];
  for (let off = 0; off < limit; off += 16) {
    const slice = bytes.subarray(off, Math.min(limit, off + 16));
    const addr = off.toString(16).padStart(8, '0');
    const hexParts = [];
    let ascii = '';
    for (let i = 0; i < 16; i++) {
      if (i < slice.length) {
        const b = slice[i];
        hexParts.push(b.toString(16).toUpperCase().padStart(2, '0'));
        ascii += b >= 0x20 && b <= 0x7e ? String.fromCharCode(b) : '.';
      } else {
        hexParts.push('  ');
      }
    }
    lines.push(`${addr}  ${hexParts.join(' ')}  |${ascii}|`);
  }
  if (truncated) {
    lines.push(`... (${bytes.byteLength} bytes total)`);
  }
  return lines.join('\n');
}

function formatHexOnly(bytes) {
  if (bytes.byteLength === 0) return '';
  const lines = [];
  for (let off = 0; off < bytes.byteLength; off += 16) {
    const slice = bytes.subarray(off, Math.min(bytes.byteLength, off + 16));
    const hex = [];
    for (let i = 0; i < slice.length; i++) {
      hex.push(slice[i].toString(16).toUpperCase().padStart(2, '0'));
    }
    lines.push(hex.join(' '));
  }
  return lines.join('\n') + '\n';
}

function parseHexValue(raw) {
  const cleaned = String(raw ?? '').replace(/\s+/g, '');
  if (cleaned.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(cleaned)) {
    throw new Error(`Invalid hexadecimal value: '${raw}'`);
  }
  const out = new Uint8Array(cleaned.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = Number.parseInt(cleaned.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

function concatUint8(chunks) {
  let total = 0;
  for (const c of chunks) total += c.byteLength;
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.byteLength;
  }
  return out;
}

/**
 * Runs a macOS-style `xattr` invocation against `yorefs` (resolving paths against `cwd`).
 *
 * @param {string[]} args - Arguments after `xattr`
 * @param {{ yorefs: import('./yorefs.mjs').YoreFS, cwd?: string }} ctx
 * @returns {Promise<{ exitCode: number, stdoutBytes: Uint8Array, stderr: string }>}
 */
export async function runXattrCommand(args, { yorefs, cwd = '/' }) {
  let mode = 'list'; // 'list' | 'print' | 'write' | 'delete' | 'clear'
  let longFormat = false;
  let hexMode = false;
  const positional = [];

  const setMode = (next) => {
    if (mode !== 'list' && mode !== next) {
      throw new Error('Cannot combine multiple xattr action flags (-p, -w, -d, -c).');
    }
    mode = next;
  };

  let stopFlags = false;
  try {
    for (let i = 0; i < args.length; i++) {
      const arg = args[i];
      if (!stopFlags && arg === '--') {
        stopFlags = true;
        continue;
      }
      if (!stopFlags && (arg === '-h' || arg === '--help')) {
        return { exitCode: 0, stdoutBytes: enc.encode(USAGE), stderr: '' };
      }
      if (!stopFlags && arg.startsWith('-') && arg.length > 1) {
        for (let j = 1; j < arg.length; j++) {
          const ch = arg[j];
          if (ch === 'l') longFormat = true;
          else if (ch === 'x') hexMode = true;
          else if (ch === 'p') setMode('print');
          else if (ch === 'w') setMode('write');
          else if (ch === 'd') setMode('delete');
          else if (ch === 'c') setMode('clear');
          else {
            return {
              exitCode: 1,
              stdoutBytes: new Uint8Array(0),
              stderr: `xattr: illegal option -- ${ch}\n${USAGE}`,
            };
          }
        }
        continue;
      }
      positional.push(arg);
    }
  } catch (err) {
    return {
      exitCode: 1,
      stdoutBytes: new Uint8Array(0),
      stderr: `xattr: ${err.message}\n${USAGE}`,
    };
  }

  const outChunks = [];
  const errLines = [];
  let exitCode = 0;

  if (mode === 'list') {
    if (positional.length === 0) {
      return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: USAGE };
    }
    const multi = positional.length > 1;
    for (const fileArg of positional) {
      let names;
      try {
        names = await yorefs.listXattr(fileArg, cwd);
      } catch (err) {
        errLines.push(`xattr: ${fileArg}: ${err?.message || err}`);
        exitCode = 1;
        continue;
      }
      for (const name of names) {
        const prefix = multi ? `${fileArg}: ` : '';
        if (!longFormat) {
          outChunks.push(enc.encode(`${prefix}${name}\n`));
          continue;
        }
        const val = await yorefs.getXattr(fileArg, name, cwd);
        if (val === null) continue;
        if (!hexMode && val.byteLength <= 64 && isPrintableUtf8(val)) {
          const text = strictUtf8.decode(val);
          outChunks.push(enc.encode(`${prefix}${name}: ${text}\n`));
        } else if (val.byteLength === 0) {
          outChunks.push(enc.encode(`${prefix}${name}:\n`));
        } else {
          const sizeNote = val.byteLength > 64 ? ` (${val.byteLength} bytes)` : '';
          const dump = formatHexAsciiLines(val, { maxInlineBytes: 64, previewBytes: 32 });
          outChunks.push(enc.encode(`${prefix}${name}:${sizeNote}\n${dump}\n`));
        }
      }
    }
    return {
      exitCode,
      stdoutBytes: concatUint8(outChunks),
      stderr: errLines.length ? errLines.join('\n') + '\n' : '',
    };
  }

  if (mode === 'print') {
    if (positional.length < 2) {
      return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: USAGE };
    }
    const attrName = positional[0];
    const files = positional.slice(1);
    const multi = files.length > 1;
    for (const fileArg of files) {
      let val;
      try {
        val = await yorefs.getXattr(fileArg, attrName, cwd);
      } catch (err) {
        errLines.push(`xattr: ${fileArg}: ${err?.message || err}`);
        exitCode = 1;
        continue;
      }
      if (val === null) {
        errLines.push(`xattr: ${fileArg}: No such xattr: ${attrName}`);
        exitCode = 1;
        continue;
      }
      if (multi) {
        outChunks.push(enc.encode(`${fileArg}: `));
      }
      if (hexMode) {
        outChunks.push(enc.encode(formatHexOnly(val)));
      } else if (isPrintableUtf8(val)) {
        const text = strictUtf8.decode(val);
        const suffix = text.endsWith('\n') ? '' : '\n';
        outChunks.push(enc.encode(text + suffix));
      } else {
        outChunks.push(val);
      }
    }
    return {
      exitCode,
      stdoutBytes: concatUint8(outChunks),
      stderr: errLines.length ? errLines.join('\n') + '\n' : '',
    };
  }

  if (mode === 'write') {
    if (positional.length < 3) {
      return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: USAGE };
    }
    const attrName = positional[0];
    const rawValue = positional[1];
    const files = positional.slice(2);
    let valueBytes;
    try {
      valueBytes = hexMode ? parseHexValue(rawValue) : enc.encode(rawValue);
    } catch (err) {
      return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: `xattr: ${err.message}\n` };
    }
    for (const fileArg of files) {
      try {
        await yorefs.setXattr(fileArg, attrName, valueBytes, cwd);
      } catch (err) {
        errLines.push(`xattr: ${fileArg}: ${err?.message || err}`);
        exitCode = 1;
      }
    }
    return {
      exitCode,
      stdoutBytes: new Uint8Array(0),
      stderr: errLines.length ? errLines.join('\n') + '\n' : '',
    };
  }

  if (mode === 'delete') {
    if (positional.length < 2) {
      return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: USAGE };
    }
    const attrName = positional[0];
    const files = positional.slice(1);
    for (const fileArg of files) {
      try {
        await yorefs.removeXattr(fileArg, attrName, cwd);
      } catch (err) {
        if (err?.code === 'ENOATTR') {
          errLines.push(`xattr: ${fileArg}: No such xattr: ${attrName}`);
        } else {
          errLines.push(`xattr: ${fileArg}: ${err?.message || err}`);
        }
        exitCode = 1;
      }
    }
    return {
      exitCode,
      stdoutBytes: new Uint8Array(0),
      stderr: errLines.length ? errLines.join('\n') + '\n' : '',
    };
  }

  if (mode === 'clear') {
    if (positional.length === 0) {
      return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: USAGE };
    }
    for (const fileArg of positional) {
      try {
        const names = await yorefs.listXattr(fileArg, cwd);
        for (const name of names) {
          await yorefs.removeXattr(fileArg, name, cwd);
        }
      } catch (err) {
        errLines.push(`xattr: ${fileArg}: ${err?.message || err}`);
        exitCode = 1;
      }
    }
    return {
      exitCode,
      stdoutBytes: new Uint8Array(0),
      stderr: errLines.length ? errLines.join('\n') + '\n' : '',
    };
  }

  return { exitCode: 1, stdoutBytes: new Uint8Array(0), stderr: USAGE };
}
