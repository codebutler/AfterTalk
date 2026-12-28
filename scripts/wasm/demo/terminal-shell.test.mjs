import test from 'node:test';
import assert from 'node:assert/strict';

import { createWasiShim } from '../gui/wasi-shim.js';
import { YoreFS, createWasiVfsBackend, normalizePath } from './yorefs.mjs';
import {
  AfterTalkShell,
  WELCOME_BANNER,
  parsePipeline,
  tokenizeCommandLine,
} from './terminal-shell.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

function createDemoMCPHarness() {
  let nextSid = 1;
  const sessions = new Map();
  const files = new Map([
    ['/', { type: 'dir' }],
    ['/ReadMe.txt', { type: 'file', data: enc.encode('Hello from AfterTalk Shared!\nLine two.\n'), fileType: 'TEXT', creator: 'ttxt' }],
    ['/Notes', { type: 'dir' }],
  ]);

  const ok = (obj) => ({ content: [{ type: 'text', text: JSON.stringify(obj) }], isError: false });
  const fail = (msg) => ({ content: [{ type: 'text', text: JSON.stringify({ error: msg }) }], isError: true });

  async function callMCPTool(name, args = {}) {
    switch (name) {
      case 'talk_discover':
        return ok({
          interface: 'wasm0',
          node_address: '65280.42',
          count: 3,
          entities: [
            { object: 'AfterTalk', type: 'AFPServer', zone: '*', address: '65280.42.250' },
            { object: 'Quadra 650', type: 'AFPServer', zone: '*', address: '65280.75.250' },
            { object: 'AfterTalk Printer', type: 'LaserWriter', zone: '*', address: '65280.42.251' },
          ].filter((e) => !args.nbp_type || args.nbp_type === '=' || e.type === args.nbp_type),
        });

      case 'talk_probe':
        return ok({
          target: args.target,
          interface: 'wasm0',
          resolved: { name: args.target, type: 'AFPServer', zone: '*', address: '65280.75.250' },
          ping: { transmitted: 3, received: 3, avg_rtt_ms: 1.4 },
          afp: { server_name: args.target, machine_type: 'Macintosh', afp_versions: ['AFPVersion 2.1'], uams: ['No User Authent'] },
        });

      case 'ana_discover':
        return ok({
          count: 1,
          workstations: [{ name: 'Quadra 650', nbp_type: 'MLS 2.0', zone: '*', address: '65280.75.39' }],
        });

      case 'ppc_list_ports':
        return ok({
          target: args.target,
          transport: 'appletalk://65280.75.154',
          count: 1,
          ports: [{ name: 'Finder', kind: 'MACS/FNDR', auth_required: false }],
        });

      case 'afp_connect': {
        const sid = `afp-${nextSid++}`;
        sessions.set(sid, { server: args.server || 'AfterTalk', volume: args.volume || 'AfterTalk Shared', readOnly: Boolean(args.read_only) });
        return ok({
          session_id: sid,
          server_name: args.server || 'AfterTalk',
          address: '65280.42.250',
          read_only: Boolean(args.read_only),
          volumes: [{ name: 'AfterTalk Shared', has_password: false }],
          opened_volume: args.volume || 'AfterTalk Shared',
        });
      }

      case 'afp_disconnect':
        sessions.delete(args.session_id);
        return ok({ disconnected: true });

      case 'afp_volumes':
        return ok({
          volume: args.volume || 'AfterTalk Shared',
          total_bytes: 50 * 1024 * 1024,
          free_bytes: 40 * 1024 * 1024,
          read_only: false,
        });

      case 'afp_ls': {
        const dir = normalizePath(args.path || '/');
        const prefix = dir === '/' ? '/' : `${dir}/`;
        const entries = [];
        for (const [k, v] of files.entries()) {
          if (k === dir || !k.startsWith(prefix)) continue;
          const rest = k.slice(prefix.length);
          if (rest.includes('/')) continue;
          entries.push({
            name: rest,
            is_directory: v.type === 'dir',
            data_fork_length: v.type === 'file' ? v.data.byteLength : 0,
            resource_fork_length: 0,
            file_type: v.fileType || null,
            creator: v.creator || null,
            modified_timestamp: 1700000000,
          });
        }
        return ok({ path: dir, entries });
      }

      case 'afp_stat': {
        const p = normalizePath(args.path || '/');
        const node = files.get(p);
        if (!node) return fail(`Object not found (-5018): ${p}`);
        return ok({
          path: p,
          entry: {
            name: p.split('/').pop() || 'AfterTalk Shared',
            is_directory: node.type === 'dir',
            data_fork_length: node.type === 'file' ? node.data.byteLength : 0,
            resource_fork_length: 0,
            file_type: node.fileType || null,
            creator: node.creator || null,
            modified_timestamp: 1700000000,
          },
        });
      }

      case 'afp_read_file': {
        const p = normalizePath(args.path);
        const node = files.get(p);
        if (!node || node.type !== 'file') return fail(`Object not found (-5018): ${p}`);
        if (args.encoding === 'base64') {
          return ok({
            path: p,
            encoding: 'base64',
            total_bytes: node.data.byteLength,
            bytes_returned: node.data.byteLength,
            content: Buffer.from(node.data).toString('base64'),
          });
        }
        return ok({
          path: p,
          encoding: 'utf8',
          total_bytes: node.data.byteLength,
          bytes_returned: node.data.byteLength,
          content: dec.decode(node.data),
        });
      }

      case 'afp_write_file': {
        const p = normalizePath(args.path);
        const data = args.encoding === 'base64'
          ? new Uint8Array(Buffer.from(args.content || '', 'base64'))
          : enc.encode(args.content || '');
        files.set(p, { type: 'file', data, fileType: 'TEXT', creator: 'ttxt' });
        return ok({ path: p, bytes_written: data.byteLength });
      }

      case 'afp_manage_entry': {
        const p = normalizePath(args.path);
        if (args.action === 'mkdir') {
          files.set(p, { type: 'dir' });
          return ok({ ok: true });
        }
        if (args.action === 'delete') {
          files.delete(p);
          return ok({ ok: true });
        }
        return fail(`Unsupported action ${args.action}`);
      }

      default:
        return fail(`Unknown tool ${name}`);
    }
  }

  return { callMCPTool, sessions, files };
}

test('shell tokenizer and pipeline parser handle quotes, escapes, pipes, and redirection', () => {
  const toks = tokenizeCommandLine(`aft afp mount "Quadra 650" 'Macintosh HD' | grep Mounted > ~/out.txt`);
  assert.deepEqual(
    toks.map((t) => `${t.kind}:${t.value}`),
    [
      'word:aft',
      'word:afp',
      'word:mount',
      'word:Quadra 650',
      'word:Macintosh HD',
      'pipe:|',
      'word:grep',
      'word:Mounted',
      'redir_out:>',
      'word:~/out.txt',
    ],
  );

  const parsed = parsePipeline(`echo "hello world" >> /tmp/log.txt`);
  assert.equal(parsed.stages.length, 1);
  assert.deepEqual(parsed.stages[0].argv, ['echo', 'hello world']);
  assert.deepEqual(parsed.redirect, { mode: 'append', target: '/tmp/log.txt' });

  assert.throws(() => tokenizeCommandLine('echo "unterminated'), /Unterminated double quote/);
  assert.throws(() => parsePipeline('| grep foo'), /unexpected token/);
});

test('AfterTalkShell prints 1-line welcome banner and runs aft help, talk discover, pipes, and AFP mount end-to-end', async () => {
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  const mcp = createDemoMCPHarness();
  let output = '';

  const shell = new AfterTalkShell({
    yorefs,
    write: (s) => { output += s; },
    callMCPTool: mcp.callMCPTool,
    getStatus: () => ({ mac: '02:af:00:00:00:01', nodeAddress: '65280.42', serverName: 'AfterTalk', serverRunning: true }),
    getSwitchSnapshot: () => ({ ports: ['aftertalk', 'system-7.5.5'], stats: { totalFrames: 42, aarpFrames: 4, nbpFrames: 12, atpFrames: 8, aspAfpFrames: 18 } }),
    getVNetSnapshot: () => ({ gatewayIp: '10.0.2.1', dhcpLeases: [], wisp: { enabled: false } }),
  });

  // 1-line welcome banner
  shell.start();
  const bannerLines = WELCOME_BANNER.split('\n');
  assert.equal(bannerLines.length, 1);
  assert.match(WELCOME_BANNER, /aft help/);
  assert.ok(output.includes(WELCOME_BANNER));

  // Both `aft help` and `aft --help` work
  const h1 = await shell.executeLine('aft help', { printOutput: false });
  assert.equal(h1.exitCode, 0);
  assert.match(h1.stdout, /AppleTalk & AFP/);
  assert.match(h1.stdout, /talk/);
  assert.match(h1.stdout, /afp/);

  const h2 = await shell.executeLine('aft --help', { printOutput: false });
  assert.equal(h2.exitCode, 0);
  assert.match(h2.stdout, /AppleTalk & AFP/);

  // Live discovery + pipeline filtering (`aft talk discover | grep AFPServer`)
  const disc = await shell.executeLine('aft talk discover | grep AFPServer', { printOutput: false });
  assert.equal(disc.exitCode, 0);
  assert.match(disc.stdout, /Quadra 650/);
  assert.match(disc.stdout, /AfterTalk/);
  assert.doesNotMatch(disc.stdout, /LaserWriter/);

  // Probe, ANA, PPC, Status
  const probe = await shell.executeLine('aft talk probe "Quadra 650"', { printOutput: false });
  assert.equal(probe.exitCode, 0);
  assert.match(probe.stdout, /AFPVersion 2\.1/);

  const ana = await shell.executeLine('aft ana discover', { printOutput: false });
  assert.equal(ana.exitCode, 0);
  assert.match(ana.stdout, /Quadra 650/);

  const ppc = await shell.executeLine('aft ppc list "Quadra 650"', { printOutput: false });
  assert.equal(ppc.exitCode, 0);
  assert.match(ppc.stdout, /Finder/);

  const status = await shell.executeLine('aft status', { printOutput: false });
  assert.equal(status.exitCode, 0);
  assert.match(status.stdout, /65280\.42/);

  // Mount AFP volume into YoreFS and browse/read/write/copy/unmount
  const mounted = await shell.executeLine('aft afp mount AfterTalk "AfterTalk Shared"', { printOutput: false });
  assert.equal(mounted.exitCode, 0);
  assert.match(mounted.stdout, /\/Volumes\/AfterTalk Shared/);

  const mountList = await shell.executeLine('mount', { printOutput: false });
  assert.equal(mountList.exitCode, 0);
  assert.match(mountList.stdout, /afp:\/\/AfterTalk\/AfterTalk Shared/);

  const lsVol = await shell.executeLine('ls "/Volumes/AfterTalk Shared"', { printOutput: false });
  assert.equal(lsVol.exitCode, 0);
  assert.match(lsVol.stdout, /ReadMe\.txt/);

  const catVol = await shell.executeLine('cat "/Volumes/AfterTalk Shared/ReadMe.txt"', { printOutput: false });
  assert.equal(catVol.exitCode, 0);
  assert.match(catVol.stdout, /Hello from AfterTalk Shared!/);

  // Redirection into mounted AFP volume + `head` + `tail` + `stat`
  const redir = await shell.executeLine('echo "Saved via Ghostty" > "/Volumes/AfterTalk Shared/terminal.txt"', { printOutput: false });
  assert.equal(redir.exitCode, 0);
  const catNew = await shell.executeLine('cat "/Volumes/AfterTalk Shared/terminal.txt"', { printOutput: false });
  assert.equal(catNew.stdout.trim(), 'Saved via Ghostty');

  // `aft afp get` downloads directly into persisted YoreFS
  const getRes = await shell.executeLine('aft afp get AfterTalk "AfterTalk Shared" /ReadMe.txt ~/downloaded.txt', { printOutput: false });
  assert.equal(getRes.exitCode, 0);
  assert.match(await yorefs.readText('/home/aftertalk/downloaded.txt'), /Hello from AfterTalk Shared!/);

  // `aft afp put` uploads from YoreFS to AFP
  await shell.executeLine('echo "Upload body" > ~/local-upload.txt', { printOutput: false });
  const putRes = await shell.executeLine('aft afp put ~/local-upload.txt AfterTalk "AfterTalk Shared" /uploaded.txt', { printOutput: false });
  assert.equal(putRes.exitCode, 0);
  assert.equal(
    (await shell.executeLine('cat "/Volumes/AfterTalk Shared/uploaded.txt"', { printOutput: false })).stdout.trim(),
    'Upload body',
  );

  // Classic Mac CR-only + MacRoman 0xA5 bullet decodes cleanly for display
  await yorefs.writeFile('/home/aftertalk/classic.txt', new Uint8Array([
    0x4c, 0x69, 0x6e, 0x65, 0x20, 0x31, 0x0d, // "Line 1\r"
    0xa5, 0x20, 0x4d, 0x61, 0x63, 0x0d,       // "• Mac\r"
  ]));
  const classicOut = await shell.executeLine('cat ~/classic.txt', { printOutput: false });
  assert.equal(classicOut.exitCode, 0);
  assert.equal(classicOut.stdout, 'Line 1\n• Mac\n');

  // `cd` into mounted volume + `umount` safely returns cwd to home
  await shell.executeLine('cd "/Volumes/AfterTalk Shared"', { printOutput: false });
  assert.equal((await shell.executeLine('pwd', { printOutput: false })).stdout.trim(), '/Volumes/AfterTalk Shared');
  const umountRes = await shell.executeLine('umount "/Volumes/AfterTalk Shared"', { printOutput: false });
  assert.equal(umountRes.exitCode, 0);
  assert.equal(shell.cwd, '/home/aftertalk');
  assert.equal(yorefs.listMounts().length, 0);
});

test('AfterTalkShell supports interactive line editing, history, Ctrl-C, and Tab completion', async () => {
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  await yorefs.writeFile('/home/aftertalk/appletalk-notes.txt', 'note');

  let out = '';
  const shell = new AfterTalkShell({
    yorefs,
    write: (s) => { out += s; },
  });
  shell.start();

  // Type "echp" -> Backspace -> "o hi" -> Enter
  shell.handleInput('echp\x7fo hi\r');
  await new Promise((r) => setTimeout(r, 15));
  assert.ok(out.includes('hi\r\n'));

  // Up arrow recalls "echo hi", Ctrl-C cancels it cleanly
  shell.handleInput('\x1b[A');
  assert.equal(shell.line, 'echo hi');
  shell.handleInput('\x03');
  assert.equal(shell.line, '');

  // Tab-complete `aft af` -> `aft afp `
  shell.handleInput('aft af\t');
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(shell.line, 'aft afp ');

  // Tab-complete file path `cat apple` -> `cat appletalk-notes.txt `
  shell.handleInput('\x03cat apple\t');
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(shell.line, 'cat appletalk-notes.txt ');
});
