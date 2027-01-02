// aft-cli.mjs
// Live `aft` command-line interface running inside the AfterTalk `/demo/` Ghostty Terminal.
//
// Talks directly to AfterTalk's live WASI virtual EtherTalk Phase 2 & AFP bridge
// (`callMCPTool`, `getStatus`, `getSwitchSnapshot`, `getVNetSnapshot`) and YoreFS
// (`/Volumes/<VolumeName>` mount table + persisted WASI VFS).

import {
  basename,
  copyMacFile,
  createAFPMountBackend,
  joinPath,
  mountAFPVolume,
  normalizePath,
  parseMCPResult,
} from './yorefs.mjs';

export const AFT_VERSION = 'AfterTalk CLI (aft) — Browser Virtual AppleTalk LAN (wasm0)';

export const AFT_SUBCOMMANDS = {
  root: ['help', 'talk', 'afp', 'ana', 'ppc', 'status'],
  talk: ['discover', 'probe', 'help'],
  afp: ['volumes', 'ls', 'cat', 'get', 'put', 'mkdir', 'rm', 'stat', 'mount', 'umount', 'help'],
  ana: ['discover', 'help'],
  ppc: ['list', 'help'],
};

const textDecoder = new TextDecoder();

function base64ToBytes(b64) {
  const str = String(b64 || '');
  if (!str) return new Uint8Array(0);
  if (typeof Buffer !== 'undefined') {
    const buf = Buffer.from(str, 'base64');
    return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  }
  const binary = atob(str);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

function formatBytes(n) {
  const num = Number(n || 0);
  if (!Number.isFinite(num) || num < 0) return '0 B';
  if (num < 1024) return `${num} B`;
  if (num < 1024 * 1024) return `${(num / 1024).toFixed(1)} KB`;
  if (num < 1024 * 1024 * 1024) return `${(num / (1024 * 1024)).toFixed(1)} MB`;
  return `${(num / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

function formatDate(tsSeconds) {
  if (!tsSeconds || !Number.isFinite(tsSeconds)) return '—';
  const d = new Date(tsSeconds * 1000);
  return d.toISOString().replace('T', ' ').slice(0, 16);
}

function padRight(str, width) {
  const s = String(str ?? '');
  return s.length >= width ? s : s + ' '.repeat(width - s.length);
}

function padLeft(str, width) {
  const s = String(str ?? '');
  return s.length >= width ? s : ' '.repeat(width - s.length) + s;
}

/**
 * Parses CLI flags and positional arguments without fragile regexes.
 * Supports `--flag value`, `--flag=value`, `-u value`, and boolean flags (`--read-only`, `--help`).
 */
function parseFlags(args, valueFlags = new Set(), boolFlags = new Set(), shortMap = {}) {
  const opts = {};
  const positional = [];
  for (let i = 0; i < args.length; i++) {
    const tok = args[i];
    if (tok === '--') {
      positional.push(...args.slice(i + 1));
      break;
    }
    if (tok.startsWith('--')) {
      const eq = tok.indexOf('=');
      const rawName = eq >= 0 ? tok.slice(2, eq) : tok.slice(2);
      const name = rawName.toLowerCase();
      if (boolFlags.has(name)) {
        opts[name] = eq >= 0 ? !/^(0|false|no)$/i.test(tok.slice(eq + 1)) : true;
        continue;
      }
      if (valueFlags.has(name)) {
        if (eq >= 0) {
          opts[name] = tok.slice(eq + 1);
        } else if (i + 1 < args.length) {
          opts[name] = args[++i];
        } else {
          throw new Error(`Missing value for --${name}`);
        }
        continue;
      }
      if (name === 'help') {
        opts.help = true;
        continue;
      }
      if (name === 'version') {
        opts.version = true;
        continue;
      }
      throw new Error(`Unknown option: --${rawName}`);
    }
    if (tok.startsWith('-') && tok.length === 2) {
      const shortKey = tok[1];
      const mapped = shortMap[shortKey];
      if (shortKey === 'h') {
        opts.help = true;
        continue;
      }
      if (shortKey === 'V') {
        opts.version = true;
        continue;
      }
      if (mapped && boolFlags.has(mapped)) {
        opts[mapped] = true;
        continue;
      }
      if (mapped && valueFlags.has(mapped)) {
        if (i + 1 < args.length) {
          opts[mapped] = args[++i];
        } else {
          throw new Error(`Missing value for -${shortKey}`);
        }
        continue;
      }
      throw new Error(`Unknown option: ${tok}`);
    }
    positional.push(tok);
  }
  return { opts, positional };
}

/**
 * `value` with each control character in its texts replaced by "?". A server or Mac chooses its names, and
 * the terminal would obey escape sequences in them.
 */
function printable(value) {
  if (typeof value === 'string') return value.replace(/[\x00-\x1f\x7f-\x9f]/g, '?');
  if (Array.isArray(value)) return value.map(printable);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, printable(item)]));
  }
  return value;
}

/** The answer of a tool, ready to show. Not for the contents of files, which go through `readRemoteFile`. */
function printableResult(res, contextLabel) {
  return printable(parseMCPResult(res, contextLabel));
}

function makeStyle(useColor) {
  if (!useColor) {
    const id = (s) => String(s ?? '');
    return { bold: id, dim: id, cyan: id, green: id, yellow: id, blue: id, red: id };
  }
  return {
    bold: (s) => `\x1b[1m${s}\x1b[0m`,
    dim: (s) => `\x1b[2m${s}\x1b[0m`,
    cyan: (s) => `\x1b[36m${s}\x1b[0m`,
    green: (s) => `\x1b[32m${s}\x1b[0m`,
    yellow: (s) => `\x1b[33m${s}\x1b[0m`,
    blue: (s) => `\x1b[34m${s}\x1b[0m`,
    red: (s) => `\x1b[31m${s}\x1b[0m`,
  };
}

function buildCredentials(opts) {
  if (opts.user) {
    return {
      isGuest: false,
      username: opts.user,
      password: opts.password ?? '',
      mcpCredentials: { mode: 'registered', username: opts.user, password: opts.password ?? '' },
    };
  }
  return {
    isGuest: true,
    username: '',
    password: '',
    mcpCredentials: { mode: 'guest' },
  };
}

function formatRootHelp(S) {
  return [
    `${S.bold('aft')} — AfterTalk AppleTalk & AFP Command-Line Tool`,
    '',
    `${S.bold('USAGE')}:`,
    '  aft <command> [subcommand] [options]',
    '',
    `${S.bold('COMMANDS')}:`,
    `  ${S.cyan('talk')}     Discover & probe AppleTalk nodes on wasm0 (NBP, AEP, AFP status)`,
    `  ${S.cyan('afp')}      Browse, transfer, and mount live AFP volumes into YoreFS (/Volumes/)`,
    `  ${S.cyan('ana')}      Discover Apple Network Assistant (ANA 3.6–4.0) workstations`,
    `  ${S.cyan('ppc')}      List Program Linking (PPC Toolbox / eppc://) applications`,
    `  ${S.cyan('status')}   Show live AppleTalk node, L2 switch, virtual TCP/IP & YoreFS mounts`,
    `  ${S.cyan('help')}     Show help for aft or any subcommand (also --help / -h)`,
    '',
    `${S.bold('EXAMPLES')}:`,
    '  aft talk discover',
    '  aft talk discover --type AFPServer',
    '  aft afp volumes AfterTalk',
    '  aft afp mount AfterTalk "AfterTalk Shared"',
    '  ls "/Volumes/AfterTalk Shared"',
    '  aft afp get AfterTalk "AfterTalk Shared" /ReadMe.txt ~/readme.txt',
    '',
    `Run ${S.dim("'aft <command> --help'")} for detailed subcommand usage.`,
  ].join('\n');
}

function formatSubHelp(cmd, S) {
  switch (cmd) {
    case 'talk':
      return [
        `${S.bold('aft talk')} — AppleTalk NBP Discovery & Node Probing`,
        '',
        'USAGE:',
        '  aft talk discover [--type <type>] [--zone <zone>] [--timeout <sec>]',
        '  aft talk probe <host>',
        '',
        'EXAMPLES:',
        '  aft talk discover',
        '  aft talk discover --type AFPServer --zone "*"',
        '  aft talk probe AfterTalk',
        '  aft talk probe "Quadra 650"',
      ].join('\n');
    case 'afp':
      return [
        `${S.bold('aft afp')} — Classic Mac AppleTalk Filing Protocol & YoreFS Mounting`,
        '',
        'USAGE:',
        '  aft afp volumes <host> [--user <u>] [--password <p>]',
        '  aft afp ls      <host> <volume> [path] [--user <u>] [--password <p>]',
        '  aft afp cat     <host> <volume> <path> [--user <u>] [--password <p>]',
        '  aft afp stat    <host> <volume> <path> [--user <u>] [--password <p>]',
        '  aft afp get     <host> <volume> <remote-path> [local-path] [--user <u>] [--password <p>]',
        '  aft afp put     <local-path> <host> <volume> <remote-path> [--user <u>] [--password <p>]',
        '  aft afp mkdir   <host> <volume> <path> [--user <u>] [--password <p>]',
        '  aft afp rm      <host> <volume> <path> [--user <u>] [--password <p>]',
        '  aft afp mount   <host> <volume> [mountpoint] [--user <u>] [--password <p>] [--volume-password <p>] [--read-only]',
        '  aft afp umount  <mountpoint>',
        '',
        'EXAMPLES:',
        '  aft afp mount AfterTalk "AfterTalk Shared"',
        '  aft afp mount "Quadra 650" "Macintosh HD"',
        '  aft afp umount "/Volumes/AfterTalk Shared"',
      ].join('\n');
    case 'ana':
      return [
        `${S.bold('aft ana')} — Apple Network Assistant Discovery`,
        '',
        'USAGE:',
        '  aft ana discover [--zone <zone>] [--timeout <sec>]',
      ].join('\n');
    case 'ppc':
      return [
        `${S.bold('aft ppc')} — Program Linking (PPC Toolbox / eppc://)`,
        '',
        'USAGE:',
        '  aft ppc list <host>',
      ].join('\n');
    case 'status':
      return [
        `${S.bold('aft status')} — Show Live Virtual AppleTalk LAN & Mount Status`,
        '',
        'USAGE:',
        '  aft status',
      ].join('\n');
    default:
      return formatRootHelp(S);
  }
}

/**
 * Reads the data fork of a file in parts, because one answer holds at most 512 KB.
 * With `encoding` 'auto' the server's choice for the first part holds for the whole file.
 */
async function readRemoteFile(invoke, sid, volume, path, encoding) {
  const contents = [];
  let offset = 0;
  for (;;) {
    const res = parseMCPResult(
      await invoke('afp_read_file', {
        session_id: sid,
        volume,
        path,
        encoding,
        offset,
        length: 512 * 1024,
      }),
      'afp_read_file',
    );
    contents.push(String(res.content ?? ''));
    encoding = res.encoding || encoding;
    const count = Number(res.bytes_returned || 0);
    const total = Number(res.total_bytes || 0);
    offset += count;
    if (offset >= total) return { encoding, contents };
    if (count === 0) throw new Error(`Only ${offset} of ${total} bytes of '${path}' could be read.`);
  }
}

function joinBase64(parts) {
  const chunks = parts.map(base64ToBytes);
  const out = new Uint8Array(chunks.reduce((sum, c) => sum + c.byteLength, 0));
  let pos = 0;
  for (const c of chunks) {
    out.set(c, pos);
    pos += c.byteLength;
  }
  return out;
}

/** A path on a volume, as `/Folder/File`, from either that or the Mac's own `Folder:File`. */
function volumePath(typed) {
  return normalizePath(`/${typed.includes('/') ? typed : typed.replaceAll(':', '/')}`);
}

/** Runs `fn` with a volume opened the way a mount opens it, and disconnects afterwards. */
async function withAFPBackend(callMCPTool, { server, volume, creds, readOnly }, fn) {
  const { username, password, isGuest } = creds;
  const backend = await createAFPMountBackend({ callMCPTool, server, volume, username, password, isGuest, readOnly });
  try {
    return await fn(backend);
  } finally {
    await backend.dispose();
  }
}

async function withEphemeralAFPSession(callMCPTool, { server, volume, creds, readOnly }, fn) {
  const invoke = (tool, args) => callMCPTool(tool, args, { clientName: 'aft-cli' });
  const connectArgs = {
    server,
    read_only: Boolean(readOnly),
    credentials: creds.mcpCredentials,
  };
  if (volume) connectArgs.volume = volume;
  const connected = printableResult(await invoke('afp_connect', connectArgs), 'afp_connect');
  const sid = connected.session_id;
  try {
    return await fn(invoke, connected, sid);
  } finally {
    if (sid) {
      await invoke('afp_disconnect', { session_id: sid }).catch(() => {});
    }
  }
}

/**
 * Executes an `aft` CLI invocation and returns `{ exitCode, stdout, stderr }`.
 *
 * @param {string[]} args - Arguments after `aft`
 * @param {object} ctx
 * @param {import('./yorefs.mjs').YoreFS} ctx.yorefs
 * @param {string} ctx.cwd
 * @param {(name: string, args: object, opts?: object) => Promise<object>} ctx.callMCPTool
 * @param {() => object|null} [ctx.getStatus]
 * @param {() => object|null} [ctx.getSwitchSnapshot]
 * @param {() => object|null} [ctx.getVNetSnapshot]
 * @param {boolean} [ctx.isTTY=true]
 */
export async function runAftCommand(args, ctx) {
  const S = makeStyle(Boolean(ctx.isTTY));
  const ok = (text) => ({ exitCode: 0, stdout: text ? `${text}\n` : '', stderr: '' });
  const fail = (msg) => ({ exitCode: 1, stdout: '', stderr: `aft: ${printable(msg)}\n` });

  if (!args || args.length === 0) {
    return ok(formatRootHelp(S));
  }

  const first = args[0];
  if (first === 'help' || first === '--help' || first === '-h') {
    const topic = args[1]?.toLowerCase();
    return ok(topic ? formatSubHelp(topic, S) : formatRootHelp(S));
  }
  if (first === '--version' || first === '-V' || first === 'version') {
    return ok(AFT_VERSION);
  }

  const cmd = first.toLowerCase();
  const rest = args.slice(1);

  if (rest.includes('--help') || rest.includes('-h') || rest[0] === 'help') {
    return ok(formatSubHelp(cmd, S));
  }

  const callMCP = ctx.callMCPTool;
  if (cmd !== 'status' && typeof callMCP !== 'function') {
    return fail('AfterTalk WASI bridge is not ready yet.');
  }

  try {
    // ── aft status ──────────────────────────────────────────────────────────
    if (cmd === 'status') {
      const st = ctx.getStatus?.() || null;
      const sw = ctx.getSwitchSnapshot?.() || null;
      const vnet = ctx.getVNetSnapshot?.() || null;
      const mounts = (ctx.yorefs?.listMounts?.() || [])
        .map(({ path, server, volume, readOnly }) => printable({ path, server, volume, readOnly }));

      const lines = [
        `${S.bold('AfterTalk Virtual LAN Status')}`,
        `  Interface:       wasm0 (${st?.mac || 'initializing'})`,
        `  AppleTalk Node:  ${st?.nodeAddress ? S.green(st.nodeAddress) : S.yellow('acquiring…')}`,
        `  Hosted AFP:      ${st?.serverName || 'AfterTalk'} (${st?.serverRunning ? S.green('running') : 'stopped'})`,
      ];
      if (sw) {
        lines.push(
          `  L2 Switch Ports: ${sw.ports?.length || 0} (${(sw.ports || []).join(', ') || 'none'})`,
          `  Frames:          total=${sw.stats?.totalFrames || 0} aarp=${sw.stats?.aarpFrames || 0} nbp=${sw.stats?.nbpFrames || 0} atp=${sw.stats?.atpFrames || 0} asp/afp=${sw.stats?.aspAfpFrames || 0}`,
        );
      }
      if (vnet) {
        const wisp = vnet.wisp?.enabled
          ? (vnet.wisp.connected ? `connected (${vnet.wisp.url})` : 'connecting…')
          : 'off';
        lines.push(`  Virtual TCP/IP:  ${vnet.gatewayIp || '10.0.2.1'}/24 (DHCP leases: ${vnet.dhcpLeases?.length || 0}, Wisp: ${wisp})`);
      }
      if (mounts.length === 0) {
        lines.push(`  YoreFS Mounts:   ${S.dim('none')} (run 'aft afp mount <host> <volume>')`);
      } else {
        lines.push(`  YoreFS Mounts:   ${mounts.length}`);
        for (const m of mounts) {
          const mode = m.readOnly ? 'ro' : 'rw';
          lines.push(`    ${S.cyan(m.path)}  <-  afp://${m.server}/${m.volume} (${mode})`);
        }
      }
      return ok(lines.join('\n'));
    }

    // ── aft talk ... ────────────────────────────────────────────────────────
    if (cmd === 'talk') {
      const sub = (rest[0] || '').toLowerCase();
      const subArgs = rest.slice(1);
      if (!sub) return ok(formatSubHelp('talk', S));

      if (sub === 'discover') {
        const { opts } = parseFlags(
          subArgs,
          new Set(['type', 'zone', 'object', 'timeout']),
          new Set(['help']),
          { t: 'type', z: 'zone', o: 'object' },
        );
        if (opts.help) return ok(formatSubHelp('talk', S));

        const payload = {
          nbp_object: opts.object || '=',
          nbp_type: opts.type || '=',
          zone: opts.zone || '*',
          group_by_machine: false,
        };
        if (opts.timeout) {
          const t = Number(opts.timeout);
          if (Number.isFinite(t) && t > 0) payload.timeout_seconds = t;
        }
        const res = printableResult(
          await callMCP('talk_discover', payload, { clientName: 'aft-cli' }),
          'talk_discover',
        );
        const entities = res.entities || [];
        if (entities.length === 0) {
          return ok(`No AppleTalk NBP services found on ${res.interface || 'wasm0'} (node ${res.node_address || '—'}).`);
        }

        const header = `${S.bold(padRight('OBJECT', 24))}  ${S.bold(padRight('TYPE', 18))}  ${S.bold(padRight('ZONE', 10))}  ${S.bold('ADDRESS')}`;
        const rows = [
          `Discovered ${entities.length} AppleTalk service${entities.length === 1 ? '' : 's'} on ${res.interface || 'wasm0'} (local ${res.node_address || '—'}):`,
          header,
        ];
        for (const e of entities) {
          rows.push(
            `${padRight(e.object, 24)}  ${S.cyan(padRight(e.type, 18))}  ${padRight(e.zone || '*', 10)}  ${e.address}`,
          );
        }
        return ok(rows.join('\n'));
      }

      if (sub === 'probe') {
        const { opts, positional } = parseFlags(subArgs, new Set(['count']), new Set(['help']));
        if (opts.help) return ok(formatSubHelp('talk', S));
        const host = positional[0];
        if (!host) return fail("Missing <host>. Usage: aft talk probe <host>");

        const probeArgs = { target: host, checks: ['resolve', 'ping', 'afp'] };
        if (opts.count) {
          const c = Number(opts.count);
          if (Number.isFinite(c) && c > 0) probeArgs.ping_count = c;
        }
        const res = printableResult(
          await callMCP('talk_probe', probeArgs, { clientName: 'aft-cli' }),
          'talk_probe',
        );
        const r = res.resolved || {};
        const lines = [
          `${S.bold('AppleTalk Probe')}: ${r.name || host}:${r.type || 'AFPServer'}@${r.zone || '*'}`,
          `  Address:     ${r.address || '—'} (${res.interface || 'wasm0'})`,
        ];
        if (res.ping) {
          if (res.ping.error) {
            lines.push(`  AEP Ping:    ${S.yellow(res.ping.error)}`);
          } else {
            const avg = typeof res.ping.avg_rtt_ms === 'number' ? `${res.ping.avg_rtt_ms.toFixed(1)} ms` : '—';
            lines.push(`  AEP Ping:    ${res.ping.received}/${res.ping.transmitted} received (avg ${avg})`);
          }
        }
        if (res.afp) {
          if (res.afp.error) {
            lines.push(`  AFP Status:  ${S.yellow(res.afp.error)}`);
          } else {
            lines.push(
              `  AFP Server:  ${S.green(res.afp.server_name || host)} (${res.afp.machine_type || 'Macintosh'})`,
              `  AFP Versions: ${(res.afp.afp_versions || []).join(', ') || '—'}`,
              `  UAMs:        ${(res.afp.uams || []).join(', ') || '—'}`,
            );
          }
        }
        return ok(lines.join('\n'));
      }

      return fail(`Unknown talk subcommand '${sub}'. Run 'aft talk --help'.`);
    }

    // ── aft afp ... ─────────────────────────────────────────────────────────
    if (cmd === 'afp') {
      const sub = (rest[0] || '').toLowerCase();
      const subArgs = rest.slice(1);
      if (!sub) return ok(formatSubHelp('afp', S));

      const { opts, positional } = parseFlags(
        subArgs,
        new Set(['user', 'password', 'volume-password']),
        new Set(['read-only', 'readonly', 'help']),
        { u: 'user', p: 'password' },
      );
      if (opts.help) return ok(formatSubHelp('afp', S));
      const creds = buildCredentials(opts);

      if (sub === 'volumes') {
        const host = positional[0];
        if (!host) return fail('Usage: aft afp volumes <host> [--user <u>] [--password <p>]');
        return await withEphemeralAFPSession(
          callMCP,
          { server: host, creds, readOnly: true },
          async (_invoke, connected) => {
            const vols = connected.volumes || [];
            if (vols.length === 0) {
              return ok(`No volumes advertised by ${connected.server_name || host}.`);
            }
            const lines = [`Volumes on ${S.bold(connected.server_name || host)} (${connected.address || 'wasm0'}):`];
            for (const v of vols) {
              const lock = v.has_password ? S.yellow(' [password]') : '';
              lines.push(`  ${S.cyan(v.name)}${lock}`);
            }
            return ok(lines.join('\n'));
          },
        );
      }

      if (sub === 'ls') {
        const [host, volume, remotePath = '/'] = positional;
        if (!host || !volume) return fail('Usage: aft afp ls <host> <volume> [path]');
        return await withEphemeralAFPSession(
          callMCP,
          { server: host, volume, creds, readOnly: true },
          async (invoke, _connected, sid) => {
            const res = printableResult(
              await invoke('afp_ls', { session_id: sid, volume, path: remotePath }),
              'afp_ls',
            );
            const entries = res.entries || [];
            if (entries.length === 0) return ok('(empty directory)');
            const lines = [];
            for (const e of entries) {
              const kind = e.is_directory ? 'd' : '-';
              const typeCode = e.is_directory ? 'DIR ' : padRight(e.file_type || '----', 4);
              const sizeStr = padLeft(e.is_directory ? '-' : formatBytes(e.data_fork_length), 9);
              const name = e.is_directory ? S.cyan(`${e.name}/`) : e.name;
              lines.push(`${kind}  ${typeCode}  ${sizeStr}  ${formatDate(e.modified_timestamp)}  ${name}`);
            }
            return ok(lines.join('\n'));
          },
        );
      }

      if (sub === 'stat') {
        const [host, volume, remotePath = '/'] = positional;
        if (!host || !volume) return fail('Usage: aft afp stat <host> <volume> <path>');
        return await withEphemeralAFPSession(
          callMCP,
          { server: host, volume, creds, readOnly: true },
          async (invoke, connected, sid) => {
            const res = printableResult(
              await invoke('afp_stat', { session_id: sid, volume, path: remotePath }),
              'afp_stat',
            );
            const e = res.entry || {};
            const lines = [
              `Server:        ${connected.server_name || host} (${volume})`,
              `Path:          ${res.path || remotePath}`,
              `Name:          ${e.name || basename(remotePath)}`,
              `Kind:          ${e.is_directory ? 'Directory' : 'File'}`,
              `Data Fork:     ${e.data_fork_length ?? 0} bytes`,
              `Resource Fork: ${e.resource_fork_length ?? 0} bytes`,
            ];
            if (e.file_type || e.creator) {
              lines.push(`Type/Creator:  '${e.file_type || '????'}' / '${e.creator || '????'}'`);
            }
            if (e.modified_timestamp) {
              lines.push(`Modified:      ${formatDate(e.modified_timestamp)}`);
            }
            return ok(lines.join('\n'));
          },
        );
      }

      if (sub === 'cat') {
        const [host, volume, remotePath] = positional;
        if (!host || !volume || !remotePath) return fail('Usage: aft afp cat <host> <volume> <path>');
        return await withEphemeralAFPSession(
          callMCP,
          { server: host, volume, creds, readOnly: true },
          async (invoke, _connected, sid) => {
            const { encoding, contents } = await readRemoteFile(invoke, sid, volume, remotePath, 'auto');
            const text = encoding === 'base64'
              ? textDecoder.decode(joinBase64(contents))
              : contents.join('');
            return {
              exitCode: 0,
              stdout: text.endsWith('\n') || text === '' ? text : `${text}\n`,
              stderr: '',
            };
          },
        );
      }

      if (sub === 'get') {
        const [host, volume, remotePath, localArg] = positional;
        if (!host || !volume || !remotePath) {
          return fail('Usage: aft afp get <host> <volume> <remote-path> [local-path]');
        }
        if (!ctx.yorefs) return fail('YoreFS is unavailable.');
        let targetPath = localArg
          ? normalizePath(localArg, ctx.cwd, ctx.yorefs.home)
          : joinPath(ctx.cwd, basename(remotePath));
        if ((await ctx.yorefs.stat(targetPath))?.type === 'dir') {
          targetPath = joinPath(targetPath, basename(remotePath));
        }
        return await withAFPBackend(callMCP, { server: host, volume, creds, readOnly: true }, async (backend) => {
          const size = await copyMacFile(
            { backend, subPath: volumePath(remotePath) },
            ctx.yorefs.resolveMount(targetPath),
            { from: remotePath, to: targetPath },
          );
          return ok(`Downloaded ${remotePath} (${formatBytes(size)}) -> ${targetPath}`);
        });
      }

      if (sub === 'put') {
        const [localArg, host, volume, remotePath] = positional;
        if (!localArg || !host || !volume || !remotePath) {
          return fail('Usage: aft afp put <local-path> <host> <volume> <remote-path>');
        }
        if (!ctx.yorefs) return fail('YoreFS is unavailable.');
        const localPath = normalizePath(localArg, ctx.cwd, ctx.yorefs.home);
        return await withAFPBackend(callMCP, { server: host, volume, creds, readOnly: false }, async (backend) => {
          const size = await copyMacFile(
            ctx.yorefs.resolveMount(localPath),
            { backend, subPath: volumePath(remotePath) },
            { from: localPath, to: remotePath },
          );
          return ok(`Uploaded ${localPath} (${formatBytes(size)}) -> afp://${host}/${volume}${remotePath.startsWith('/') ? '' : '/'}${remotePath}`);
        });
      }

      if (sub === 'mkdir') {
        const [host, volume, remotePath] = positional;
        if (!host || !volume || !remotePath) return fail('Usage: aft afp mkdir <host> <volume> <path>');
        return await withEphemeralAFPSession(
          callMCP,
          { server: host, volume, creds, readOnly: false },
          async (invoke, _connected, sid) => {
            printableResult(
              await invoke('afp_manage_entry', { session_id: sid, volume, action: 'mkdir', path: remotePath }),
              'afp_manage_entry(mkdir)',
            );
            return ok(`Created directory ${remotePath} on ${host}/${volume}`);
          },
        );
      }

      if (sub === 'rm') {
        const [host, volume, remotePath] = positional;
        if (!host || !volume || !remotePath) return fail('Usage: aft afp rm <host> <volume> <path>');
        return await withEphemeralAFPSession(
          callMCP,
          { server: host, volume, creds, readOnly: false },
          async (invoke, _connected, sid) => {
            printableResult(
              await invoke('afp_manage_entry', { session_id: sid, volume, action: 'delete', path: remotePath }),
              'afp_manage_entry(delete)',
            );
            return ok(`Removed ${remotePath} on ${host}/${volume}`);
          },
        );
      }

      if (sub === 'mount') {
        const [host, volume, mountPointArg] = positional;
        if (!host || !volume) {
          return fail('Usage: aft afp mount <host> <volume> [mountpoint] [--user <u>] [--password <p>] [--volume-password <p>] [--read-only]');
        }
        if (!ctx.yorefs) return fail('YoreFS is unavailable.');
        const mountPath = mountPointArg
          ? normalizePath(mountPointArg, ctx.cwd, ctx.yorefs.home)
          : null;
        const rec = await mountAFPVolume(ctx.yorefs, {
          callMCPTool: callMCP,
          server: host,
          volume,
          mountPath,
          username: creds.username,
          password: creds.password,
          volumePassword: String(opts['volume-password'] || ''),
          isGuest: creds.isGuest,
          readOnly: Boolean(opts['read-only'] || opts.readonly),
        });
        const mode = rec.readOnly ? 'read-only' : 'read/write';
        return ok(`Mounted afp://${printable(rec.server)}/${printable(rec.volume)} at ${S.green(printable(rec.path))} (${mode})`);
      }

      if (sub === 'umount' || sub === 'unmount') {
        const target = positional[0];
        if (!target) return fail('Usage: aft afp umount <mountpoint>');
        if (!ctx.yorefs) return fail('YoreFS is unavailable.');
        const norm = normalizePath(target, ctx.cwd, ctx.yorefs.home);
        const removed = await ctx.yorefs.unmount(norm);
        if (!removed) return fail(`Not mounted: ${norm}`);
        return ok(`Unmounted ${norm}`);
      }

      return fail(`Unknown afp subcommand '${sub}'. Run 'aft afp --help'.`);
    }

    // ── aft ana ... ─────────────────────────────────────────────────────────
    if (cmd === 'ana') {
      const sub = (rest[0] || '').toLowerCase();
      const subArgs = rest.slice(1);
      if (!sub) return ok(formatSubHelp('ana', S));

      if (sub === 'discover') {
        const { opts } = parseFlags(
          subArgs,
          new Set(['zone', 'timeout']),
          new Set(['help']),
          { z: 'zone' },
        );
        if (opts.help) return ok(formatSubHelp('ana', S));
        const payload = { zone: opts.zone || '*' };
        if (opts.timeout) {
          const t = Number(opts.timeout);
          if (Number.isFinite(t) && t > 0) payload.timeout_seconds = t;
        }
        const res = printableResult(
          await callMCP('ana_discover', payload, { clientName: 'aft-cli' }),
          'ana_discover',
        );
        const list = res.workstations || [];
        if (list.length === 0) {
          return ok('No Apple Network Assistant (MLS 2.0) workstations discovered on wasm0.');
        }
        const lines = [
          `Discovered ${list.length} ANA workstation${list.length === 1 ? '' : 's'}:`,
          `${S.bold(padRight('WORKSTATION', 24))}  ${S.bold(padRight('NBP TYPE', 12))}  ${S.bold('ADDRESS')}`,
        ];
        for (const ws of list) {
          lines.push(`${padRight(ws.name, 24)}  ${S.cyan(padRight(ws.nbp_type || 'MLS 2.0', 12))}  ${ws.address}`);
        }
        return ok(lines.join('\n'));
      }

      return fail(`Unknown ana subcommand '${sub}'. Run 'aft ana --help'.`);
    }

    // ── aft ppc ... ─────────────────────────────────────────────────────────
    if (cmd === 'ppc') {
      const sub = (rest[0] || '').toLowerCase();
      const subArgs = rest.slice(1);
      if (!sub) return ok(formatSubHelp('ppc', S));

      if (sub === 'list') {
        const { opts, positional } = parseFlags(subArgs, new Set(['protocol']), new Set(['help']));
        if (opts.help) return ok(formatSubHelp('ppc', S));
        const host = positional[0];
        if (!host) return fail('Usage: aft ppc list <host>');
        const payload = { target: host };
        if (opts.protocol) payload.protocol = opts.protocol;
        const res = printableResult(
          await callMCP('ppc_list_ports', payload, { clientName: 'aft-cli' }),
          'ppc_list_ports',
        );
        const ports = res.ports || [];
        if (ports.length === 0) {
          return ok(`No linkable PPC ports reported by ${res.target || host} (${res.transport || 'wasm0'}).`);
        }
        const lines = [
          `Program Linking ports on ${S.bold(res.target || host)} (${res.transport || 'wasm0'}):`,
          `${S.bold(padRight('APPLICATION', 28))}  ${S.bold(padRight('KIND', 14))}  ${S.bold('AUTH')}`,
        ];
        for (const p of ports) {
          lines.push(
            `${padRight(p.name, 28)}  ${S.cyan(padRight(p.kind || '—', 14))}  ${p.auth_required ? 'required' : 'guest'}`,
          );
        }
        return ok(lines.join('\n'));
      }

      return fail(`Unknown ppc subcommand '${sub}'. Run 'aft ppc --help'.`);
    }

    return fail(`Unknown command '${first}'. Run 'aft help' to see available commands.`);
  } catch (err) {
    return fail(String(err?.message || err));
  }
}
