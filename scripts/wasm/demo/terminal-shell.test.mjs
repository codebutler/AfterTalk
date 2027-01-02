import test from 'node:test';
import assert from 'node:assert/strict';

import { createWasiShim } from '../gui/wasi-shim.js';
import { YoreFS, createWasiVfsBackend, normalizePath } from './yorefs.mjs';
import { BusyBoxShell, OscMarkerFilter, WELCOME_BANNER, shellQuote } from './busybox-shell.mjs';
import { createYoreFSAdapter } from './sync-vfs-bridge.mjs';
import {
  OP,
  createSab,
  decodeRequest,
  decodeSpawn,
  decodeSpawnPipeline,
  decodeSpawnRedirect,
  encodeRequest,
  encodeSpawn,
  encodeSpawnPipeline,
  encodeSpawnRedirect,
  viewsOf,
} from './sync-vfs-bridge.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

function createDemoMCPHarness() {
  let nextSid = 1;
  const sessions = new Map();
  const files = new Map([
    ['/', { type: 'dir' }],
    [
      '/ReadMe.txt',
      {
        type: 'file',
        data: enc.encode('Hello from AfterTalk Shared!\nLine two.\nLine three.\n'),
        fileType: 'TEXT',
        creator: 'ttxt',
      },
    ],
    ['/Notes', { type: 'dir' }],
    [
      '/Notes/AppleTalk.txt',
      {
        type: 'file',
        data: enc.encode('EtherTalk Phase 2\nAFP 2.1\n'),
        fileType: 'TEXT',
        creator: 'ttxt',
      },
    ],
  ]);

  const calls = [];
  const ok = (obj) => ({ content: [{ type: 'text', text: JSON.stringify(obj) }], isError: false });
  const fail = (msg) => ({ content: [{ type: 'text', text: JSON.stringify({ error: msg }) }], isError: true });

  async function callMCPTool(name, args = {}) {
    calls.push({ name, args });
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
          afp: {
            server_name: args.target,
            machine_type: 'Macintosh',
            afp_versions: ['AFPVersion 2.1'],
            uams: ['No User Authent'],
          },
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
        sessions.set(sid, {
          server: args.server || 'AfterTalk',
          volume: args.volume || 'AfterTalk Shared',
          readOnly: Boolean(args.read_only),
        });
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
          if (v.invisible && !args.include_hidden) continue;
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
        // At most 512 KB for each call, like the real server.
        const offset = args.offset ?? 0;
        const part = node.data.subarray(offset, offset + Math.min(args.length ?? Infinity, 512 * 1024));
        const encoding = args.encoding === 'base64' ? 'base64' : 'utf8';
        return ok({
          path: p,
          encoding,
          total_bytes: node.data.byteLength,
          bytes_returned: part.byteLength,
          content: encoding === 'base64' ? Buffer.from(part).toString('base64') : dec.decode(part),
        });
      }

      case 'afp_write_file': {
        const p = normalizePath(args.path);
        if (/full/.test(p) && args.content) return fail('Disk full');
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

  return { callMCPTool, sessions, files, calls };
}

test('SAB futex codecs round-trip VFS, spawn, pipeline, and redirect frames accurately', () => {
  const sab = createSab(4096);
  const v = viewsOf(sab);

  // VFS write request
  const payload = enc.encode('hello-vfs');
  encodeRequest(v, OP.WRITE, { path: '/tmp/test.txt', offset: 12, argLen: payload.length, data: payload });
  const req = decodeRequest(v);
  assert.equal(req.op, OP.WRITE);
  assert.equal(req.path, '/tmp/test.txt');
  assert.equal(req.offset, 12);
  assert.equal(dec.decode(req.writeData), 'hello-vfs');

  // Spawn request (`cwd\0arg0\0arg1\0`)
  const spawnBuf = enc.encode('/home/aftertalk\0grep\0-i\0aftertalk\0');
  encodeSpawn(v, spawnBuf, 3);
  const sp = decodeSpawn(v);
  assert.equal(sp.cwd, '/home/aftertalk');
  assert.deepEqual(sp.argv, ['grep', '-i', 'aftertalk']);

  // Pipeline request (`cwd\0[nstages:i32][argc:i32]args...`)
  const cwdB = enc.encode('/tmp\0');
  const s1a = enc.encode('aft\0talk\0discover\0');
  const s2a = enc.encode('grep\0AFPServer\0');
  const pBuf = new Uint8Array(cwdB.length + 4 + 4 + s1a.length + 4 + s2a.length);
  const dv = new DataView(pBuf.buffer);
  let off = 0;
  pBuf.set(cwdB, off); off += cwdB.length;
  dv.setInt32(off, 2, true); off += 4;
  dv.setInt32(off, 3, true); off += 4;
  pBuf.set(s1a, off); off += s1a.length;
  dv.setInt32(off, 2, true); off += 4;
  pBuf.set(s2a, off);
  encodeSpawnPipeline(v, pBuf, 2);
  const pl = decodeSpawnPipeline(v);
  assert.equal(pl.cwd, '/tmp');
  assert.deepEqual(pl.stages, [['aft', 'talk', 'discover'], ['grep', 'AFPServer']]);

  // Redirect request
  const rCwd = enc.encode('/home/aftertalk\0');
  const rArg = enc.encode('cat\0');
  const rPath = enc.encode('out.txt\0');
  const rBuf = new Uint8Array(rCwd.length + 8 + rArg.length + 8 + rPath.length);
  const rdv = new DataView(rBuf.buffer);
  let roff = 0;
  rBuf.set(rCwd, roff); roff += rCwd.length;
  rdv.setInt32(roff, 1, true); roff += 4;
  rdv.setInt32(roff, 1, true); roff += 4;
  rBuf.set(rArg, roff); roff += rArg.length;
  rdv.setInt32(roff, 1, true); roff += 4; // fd 1
  rdv.setInt32(roff, 0, true); roff += 4; // op 0 (>)
  rBuf.set(rPath, roff);
  encodeSpawnRedirect(v, rBuf, 1, 1);
  const rd = decodeSpawnRedirect(v);
  assert.equal(rd.cwd, '/home/aftertalk');
  assert.deepEqual(rd.argv, ['cat']);
  assert.deepEqual(rd.redirs, [{ fd: 1, op: 0, path: 'out.txt' }]);
});

test('BusyBox ash + busybox.wasm runs real POSIX pipelines, globs, redirects, awk/wc/grep/sha256sum, and live aft + AFP mounts', async () => {
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  const mcp = createDemoMCPHarness();
  let output = '';

  const shell = new BusyBoxShell({
    yorefs,
    write: (chunk) => {
      output += typeof chunk === 'string' ? chunk : dec.decode(chunk);
    },
    callMCPTool: mcp.callMCPTool,
    getStatus: () => ({
      mac: '02:af:00:00:00:01',
      nodeAddress: '65280.42',
      serverName: 'AfterTalk',
      serverRunning: true,
    }),
    getSwitchSnapshot: () => ({
      ports: ['aftertalk', 'system-7.5.5'],
      stats: { totalFrames: 42, aarpFrames: 4, nbpFrames: 12, atpFrames: 8, aspAfpFrames: 18 },
    }),
    getVNetSnapshot: () => ({ gatewayIp: '10.0.2.1', dhcpLeases: [], wisp: { enabled: false } }),
  });

  try {
    await shell.start();
    assert.equal(WELCOME_BANNER.split('\n').length, 1);
    assert.match(WELCOME_BANNER, /aft help/);
    assert.ok(output.includes(WELCOME_BANNER));
    assert.equal(shell.cwd, '/home/aftertalk');

    // Real POSIX ash arithmetic, variables, and subshells
    const math = await shell.executeLine('x=6; y=7; echo $((x * y))', { printOutput: false });
    assert.equal(math.exitCode, 0);
    assert.equal(math.stdout.trim(), '42');

    // `aft help` & `aft --help`
    const h1 = await shell.executeLine('aft help', { printOutput: false });
    assert.equal(h1.exitCode, 0);
    assert.match(h1.stdout, /AppleTalk & AFP/);

    // Real BusyBox `grep` + `awk` piped directly from live `aft talk discover`!
    const piped = await shell.executeLine(
      "aft talk discover | grep AFPServer | awk '{print $1}' | sort",
      { printOutput: false },
    );
    assert.equal(piped.exitCode, 0);
    assert.match(piped.stdout, /AfterTalk/);
    assert.match(piped.stdout, /Quadra/);
    assert.doesNotMatch(piped.stdout, /LaserWriter/);

    // Command substitution $(aft ...) + redirection into local WASI VFS
    const subst = await shell.executeLine(
      'node=$(aft status | grep "AppleTalk Node"); echo "GOT:$node"',
      { printOutput: false },
    );
    assert.equal(subst.exitCode, 0);
    assert.match(subst.stdout, /GOT:.*65280\.42/);

    // Mount AFP volume into YoreFS
    const mounted = await shell.executeLine(
      'aft afp mount AfterTalk "AfterTalk Shared"',
      { printOutput: false },
    );
    assert.equal(mounted.exitCode, 0);
    assert.match(mounted.stdout, /\/Volumes\/AfterTalk Shared/);

    const mountList = await shell.executeLine('mount', { printOutput: false });
    assert.equal(mountList.exitCode, 0);
    assert.match(mountList.stdout, /afp:\/\/AfterTalk\/AfterTalk Shared/);

    // Real BusyBox `ls -la`, `wc -l`, `sha256sum` over live mounted AFP share!
    const lsVol = await shell.executeLine('ls -la "/Volumes/AfterTalk Shared"', { printOutput: false });
    assert.equal(lsVol.exitCode, 0);
    assert.match(lsVol.stdout, /ReadMe\.txt/);
    assert.match(lsVol.stdout, /Notes/);

    const wcRes = await shell.executeLine('wc -l "/Volumes/AfterTalk Shared/ReadMe.txt"', { printOutput: false });
    assert.equal(wcRes.exitCode, 0);
    assert.match(wcRes.stdout.trim(), /^3\b/);

    const shaRes = await shell.executeLine('sha256sum "/Volumes/AfterTalk Shared/ReadMe.txt"', { printOutput: false });
    assert.equal(shaRes.exitCode, 0);
    assert.match(shaRes.stdout.trim(), /^[0-9a-f]{64}\s+/);

    // Real POSIX `ash` glob + `for` loop across `/Volumes/*/*`!
    const loopRes = await shell.executeLine(
      'for f in /Volumes/*/*; do echo "ITEM:$f"; done',
      { printOutput: false },
    );
    assert.equal(loopRes.exitCode, 0);
    assert.match(loopRes.stdout, /ITEM:\/Volumes\/AfterTalk Shared\/ReadMe\.txt/);
    assert.match(loopRes.stdout, /ITEM:\/Volumes\/AfterTalk Shared\/Notes/);

    // Redirect `aft afp cat` output to local file + read back with BusyBox `cat` & `sed`
    const redirAft = await shell.executeLine(
      'aft afp cat AfterTalk "AfterTalk Shared" /ReadMe.txt > /home/aftertalk/out.txt && sed -n "1p" /home/aftertalk/out.txt',
      { printOutput: false },
    );
    assert.equal(redirAft.exitCode, 0);
    assert.equal(redirAft.stdout.trim(), 'Hello from AfterTalk Shared!');

    // Write directly into mounted AFP volume via shell redirection & read back
    const writeAfp = await shell.executeLine(
      'echo "Saved via BusyBox ash" > "/Volumes/AfterTalk Shared/busybox.txt" && cat "/Volumes/AfterTalk Shared/busybox.txt"',
      { printOutput: false },
    );
    assert.equal(writeAfp.exitCode, 0);
    assert.equal(writeAfp.stdout.trim(), 'Saved via BusyBox ash');

    // Live `$PWD` tracking across `cd` into mounted volume
    const cdRes = await shell.executeLine('cd "/Volumes/AfterTalk Shared" && pwd', { printOutput: false });
    assert.equal(cdRes.exitCode, 0);
    assert.equal(cdRes.stdout.trim(), '/Volumes/AfterTalk Shared');
    assert.equal(shell.cwd, '/Volumes/AfterTalk Shared');

    // `/dev/null` redirection
    const devNull = await shell.executeLine('ls /no/such/path 2>/dev/null; echo ok', { printOutput: false });
    assert.equal(devNull.exitCode, 0);
    assert.equal(devNull.stdout.trim(), 'ok');
    assert.equal(devNull.stderr.trim(), '');

    // Built-ins that print to another descriptor leave the shell's own output as it was
    const toStderr = await shell.executeLine('echo one >&2', { printOutput: false });
    assert.deepEqual([toStderr.stdout, toStderr.stderr], ['', 'one\n']);
    const both = await shell.executeLine('echo err >&2 2>/dev/null; echo two 2>&1; echo three', { printOutput: false });
    assert.deepEqual([both.stdout, both.stderr], ['two\nthree\n', 'err\n']);

    // A program's output can't go to a folder that isn't there
    const noFolder = await shell.executeLine('ls > /nodir/list; echo rc=$?', { printOutput: false });
    assert.equal(noFolder.stdout, 'rc=1\n');
    assert.match(noFolder.stderr, /nonexistent directory/);
    assert.equal(wasi.stat('/nodir'), null);

    // Return home & unmount cleanly
    await shell.executeLine('cd ~', { printOutput: false });
    assert.equal(shell.cwd, '/home/aftertalk');
    const umountRes = await shell.executeLine('umount "/Volumes/AfterTalk Shared"', { printOutput: false });
    assert.equal(umountRes.exitCode, 0);
    assert.equal(yorefs.listMounts().length, 0);
  } finally {
    shell.dispose();
  }
});

test('BusyBoxShell supports interactive line editing, history, Ctrl-C, and Tab completion', async () => {
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  await yorefs.writeFile('/home/aftertalk/appletalk-notes.txt', 'note\n');

  let out = '';
  const shell = new BusyBoxShell({
    yorefs,
    write: (chunk) => {
      out += typeof chunk === 'string' ? chunk : dec.decode(chunk);
    },
  });

  try {
    await shell.start();

    // Type "echp" -> Backspace -> "o hi" -> Enter
    shell.handleInput('echp\x7fo hi\r');
    const t0 = Date.now();
    while (!out.includes('hi\n') && !out.includes('hi\r\n') && Date.now() - t0 < 5000) {
      await new Promise((r) => setTimeout(r, 20));
    }
    assert.match(out, /hi[\r\n]/);

    // Wait briefly for ash to return to prompt
    while (!shell._atPrompt && Date.now() - t0 < 5000) {
      await new Promise((r) => setTimeout(r, 10));
    }

    // Up arrow recalls "echo hi", Ctrl-C clears line cleanly
    shell.handleInput('\x1b[A');
    assert.equal(shell.line, 'echo hi');
    shell.handleInput('\x03');
    assert.equal(shell.line, '');

    // A line with a password is not kept
    for (const option of ['--password', '--volume-password']) {
      shell._remember(`aft afp mount Shared ${option} secret`);
      assert.equal(shell.history.at(-1), 'echo hi');
    }

    // Keys move over and remove a whole emoji
    shell.handleInput('a😀b😀\x7f');
    assert.equal(shell.line, 'a😀b');
    shell.handleInput('\x1b[D\x1b[D');
    assert.equal(shell.cursor, 1);
    shell.handleInput('\x1b[C\x02\x1b[3~');
    assert.equal(shell.line, 'ab');
    shell.handleInput('\x03');

    // Tab-complete `aft af` -> `aft afp `
    shell.handleInput('aft af\t');
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(shell.line, 'aft afp ');

    // Tab-complete BusyBox applet `sha256` -> `sha256sum `
    shell.handleInput('\x03sha256\t');
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(shell.line, 'sha256sum ');

    // Tab-complete file path `cat apple` -> `cat appletalk-notes.txt `
    shell.handleInput('\x03cat apple\t');
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(shell.line, 'cat appletalk-notes.txt ');
  } finally {
    shell.dispose();
  }
});

test('BusyBoxShell supports macOS-style xattr command with list, -l, -p/-px, -w/-wx, -d, and BusyBox pipes', async () => {
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });

  // Seed a classic file in ~/Shared with FinderInfo (32 bytes) + large ResourceFork (200 bytes)
  wasi.mkdir('/home/aftertalk/Shared', { recursive: true });
  wasi.writeFile('/home/aftertalk/Shared/ReadMe.txt', enc.encode('Welcome to AfterTalk Shared!\n'));
  const finderInfo = new Uint8Array(32);
  finderInfo.set(enc.encode('TEXTttxt'), 0);
  wasi.setXattr('/home/aftertalk/Shared/ReadMe.txt', 'com.apple.FinderInfo', finderInfo);

  const largeRsrc = new Uint8Array(200);
  largeRsrc.set([0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0xc8], 0);
  for (let i = 8; i < largeRsrc.length; i++) largeRsrc[i] = i & 0xff;
  wasi.setXattr('/home/aftertalk/Shared/ReadMe.txt', 'com.apple.ResourceFork', largeRsrc);

  const shell = new BusyBoxShell({
    yorefs,
    write: () => {},
  });

  try {
    await shell.start({ printBanner: false });

    // 1. List attribute names
    const lsAttrs = await shell.executeLine('xattr ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(lsAttrs.exitCode, 0);
    assert.deepEqual(lsAttrs.stdout.trim().split('\n'), [
      'com.apple.FinderInfo',
      'com.apple.ResourceFork',
    ]);

    // 2. Pipe into real BusyBox grep
    const piped = await shell.executeLine('xattr ~/Shared/ReadMe.txt | grep FinderInfo', { printOutput: false });
    assert.equal(piped.exitCode, 0);
    assert.equal(piped.stdout.trim(), 'com.apple.FinderInfo');

    // 3. Long listing (-l) shows TEXTttxt hex/ASCII dump and summarizes large ResourceFork
    const longRes = await shell.executeLine('xattr -l ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(longRes.exitCode, 0);
    assert.match(longRes.stdout, /com\.apple\.FinderInfo:/);
    assert.match(longRes.stdout, /54 45 58 54 74 74 78 74/);
    assert.match(longRes.stdout, /\|TEXTttxt\.\.\.\.\.\.\.\.\|/);
    assert.match(longRes.stdout, /com\.apple\.ResourceFork: \(200 bytes\)/);
    assert.match(longRes.stdout, /\.\.\. \(200 bytes total\)/);

    // 4. Print hex (-px) and raw binary piped into BusyBox wc -c
    const pxRes = await shell.executeLine('xattr -px com.apple.FinderInfo ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(pxRes.exitCode, 0);
    assert.match(pxRes.stdout, /^54 45 58 54 74 74 78 74 00 00 00 00 00 00 00 00/);

    const rawCount = await shell.executeLine('xattr -p com.apple.ResourceFork ~/Shared/ReadMe.txt | wc -c', { printOutput: false });
    assert.equal(rawCount.exitCode, 0);
    assert.equal(rawCount.stdout.trim(), '200');

    // 5. Write UTF-8 (-w), read back (-p), write hex (-wx), read back (-px)
    const wrUtf8 = await shell.executeLine('xattr -w user.comment "Classic Mac" ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(wrUtf8.exitCode, 0);
    const rdUtf8 = await shell.executeLine('xattr -p user.comment ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(rdUtf8.exitCode, 0);
    assert.equal(rdUtf8.stdout.trim(), 'Classic Mac');

    const wrHex = await shell.executeLine('xattr -wx org.aftertalk.ProDOSInfo "04 00 00 00 00 00" ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(wrHex.exitCode, 0);
    const rdHex = await shell.executeLine('xattr -p -x org.aftertalk.ProDOSInfo ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(rdHex.exitCode, 0);
    assert.equal(rdHex.stdout.trim(), '04 00 00 00 00 00');

    // 6. Delete (-d) and verify missing attribute returns exit code 1
    const delOk = await shell.executeLine('xattr -d user.comment ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(delOk.exitCode, 0);
    const delMissing = await shell.executeLine('xattr -d user.comment ~/Shared/ReadMe.txt', { printOutput: false });
    assert.equal(delMissing.exitCode, 1);
    assert.match(delMissing.stderr, /No such xattr: user\.comment/);

    // 7. Long listing shows UTF-8 inline for printable text
    await shell.executeLine('xattr -w user.tag "vintage" ~/Shared/ReadMe.txt', { printOutput: false });
    const longText = await shell.executeLine('xattr -l ~/Shared/ReadMe.txt | grep user.tag', { printOutput: false });
    assert.equal(longText.exitCode, 0);
    assert.equal(longText.stdout.trim(), 'user.tag: vintage');
  } finally {
    shell.dispose();
  }
});

/** A started shell on an empty file system, and what it printed. */
async function startShell(options = {}) {
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  const screen = { text: '' };
  const shell = new BusyBoxShell({
    yorefs,
    write: (chunk) => {
      screen.text += typeof chunk === 'string' ? chunk : dec.decode(chunk);
    },
    ...options,
  });
  await shell.start({ printBanner: false });
  const run = (line) => shell.runInteractiveCommand(line, { silent: true });
  return { wasi, yorefs, shell, screen, run };
}

async function until(condition, what) {
  const deadline = Date.now() + 5000;
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`Timed out: ${what}`);
    await new Promise((r) => setTimeout(r, 10));
  }
}

test('a name that ends in white space is another file', async () => {
  const { wasi, yorefs, shell, run } = await startShell();
  try {
    wasi.writeFile('/home/aftertalk/Foo', enc.encode('PLAIN'));
    await run("echo other > 'Foo '");
    assert.equal(dec.decode(wasi.readFile('/home/aftertalk/Foo')), 'PLAIN');
    assert.equal(dec.decode(wasi.readFile('/home/aftertalk/Foo ')), 'other\n');
    assert.equal((await run('cat Foo\\ ')).stdout, 'other\n');

    // The Finder's own name for the file of a custom icon.
    wasi.writeFile('/home/aftertalk/icon/Icon\r', new Uint8Array(3));
    await yorefs.cp('/home/aftertalk/icon', '/home/aftertalk/icon2', { recursive: true });
    assert.equal(wasi.readFile('/home/aftertalk/icon2/Icon\r').length, 3);
  } finally {
    shell.dispose();
  }
});

test('rm -r deletes a folder with hundreds of files, and invisible ones', async () => {
  const mcp = createDemoMCPHarness();
  const { wasi, shell, run } = await startShell({ callMCPTool: mcp.callMCPTool });
  try {
    for (let i = 0; i < 400; i++) wasi.writeFile(`/home/aftertalk/big/file-number-${i}`, new Uint8Array(1));
    assert.deepEqual(await run('rm -r big'), { exitCode: 0, stdout: '', stderr: '' });
    assert.equal(wasi.stat('/home/aftertalk/big'), null);

    await run('aft afp mount AfterTalk "AfterTalk Shared"');
    mcp.files.set('/Notes/Icon\r', { type: 'file', data: new Uint8Array(0), invisible: true });
    const removed = await run('rm -r "/Volumes/AfterTalk Shared/Notes"');
    assert.equal(removed.stderr, '');
    assert.equal(mcp.files.has('/Notes'), false);
  } finally {
    shell.dispose();
  }
});

test('a wrong number for sleep only fails that command', async () => {
  const { shell, run } = await startShell();
  try {
    for (const number of ['1x', '-1']) {
      const failed = await run(`sleep ${number}`);
      assert.notEqual(failed.exitCode, 0, number);
      assert.match(failed.stderr, /sleep/, number);
    }
    assert.deepEqual(await run('sleep 0.1 && echo slept'), { exitCode: 0, stdout: 'slept\n', stderr: '' });
  } finally {
    shell.dispose();
  }
});

test('touch creates a file, and sets dates', async () => {
  const mcp = createDemoMCPHarness();
  const { wasi, shell, run } = await startShell({ callMCPTool: mcp.callMCPTool });
  const done = { exitCode: 0, stdout: '', stderr: '' };
  const modified = (name) => wasi.stat(`/home/aftertalk/${name}`)?.mtimeMs;
  const date = Date.UTC(2001, 2, 24, 12, 30);
  try {
    assert.deepEqual(await run('touch new; echo $? n*'), { exitCode: 0, stdout: '0 new\n', stderr: '' });
    assert.deepEqual(await run('touch -c none'), done);
    assert.equal(modified('none'), undefined);

    for (const name of ['new', 'dated']) {
      assert.deepEqual(await run(`touch -d '2001-03-24 12:30:00' ${name}`), done);
      assert.equal(modified(name), date, name);
    }
    // BusyBox reports owner and permissions, which this file system doesn't have.
    assert.doesNotMatch((await run('cp -p dated copy; touch -r dated other')).stderr, /times/);
    assert.equal(modified('copy'), date);
    assert.equal(modified('other'), date);

    const before = Date.now();
    assert.deepEqual(await run('touch dated'), done);
    assert.ok(modified('dated') >= before);

    // What is written just before must not set the date again when it is stored.
    await run("exec 3> open; echo text >&3; touch -d '2001-03-24 12:30:00' open; exec 3>&-");
    assert.equal(modified('open'), date);
    assert.equal((await run('cat open')).stdout, 'text\n');

    await run('aft afp mount AfterTalk "AfterTalk Shared"; cd "/Volumes/AfterTalk Shared"');
    assert.deepEqual(await run('touch made'), done);
    assert.ok(mcp.files.has('/made'));
    const refused = await run('touch ReadMe.txt');
    assert.notEqual(refused.exitCode, 0);
    assert.match(refused.stderr, /ReadMe\.txt/);
    assert.doesNotMatch((await run('cp -p ~/copy .; mv ~/other .')).stderr, /times/);
    assert.ok(mcp.files.has('/copy') && mcp.files.has('/other'));
  } finally {
    shell.dispose();
  }
});

test('a folder where a file belongs gives an ordinary error', async () => {
  const { wasi, shell, run } = await startShell();
  try {
    wasi.writeFile('/home/aftertalk/file', enc.encode('text'));
    await run('mkdir folder');
    const tail = await run('tail folder');
    assert.notEqual(tail.exitCode, 0);
    assert.match(tail.stderr, /^tail: .*Is a directory\n$/);

    for (const command of ['mv file missing/', 'cp file missing/', 'touch missing/', 'touch missing/.', 'echo x > missing/',
      'cat file/', 'touch file/.']) {
      const failed = await run(command);
      assert.notEqual(failed.exitCode, 0, command);
      assert.equal(wasi.stat('/home/aftertalk/missing'), null, command);
    }
    assert.equal((await run('cat file')).stdout, 'text');
    assert.deepEqual(await run('mv folder/ renamed/ && mv file renamed/ && echo renamed/*'),
      { exitCode: 0, stdout: 'renamed/file\n', stderr: '' });
  } finally {
    shell.dispose();
  }
});

test('a file is stored once, and every program sees what was written', async () => {
  const mcp = createDemoMCPHarness();
  const { wasi, shell, run } = await startShell({ callMCPTool: mcp.callMCPTool });
  const volume = '"/Volumes/AfterTalk Shared"';
  try {
    const big = new Uint8Array(1 << 20).map((_, i) => i * 7);
    wasi.writeFile('/home/aftertalk/big', big);
    await run('aft afp mount AfterTalk "AfterTalk Shared"');

    mcp.calls.length = 0;
    assert.equal((await run(`cp big ${volume}/big`)).stderr, '');
    // Once to create it, once with the content.
    assert.equal(mcp.calls.filter((c) => c.name === 'afp_write_file').length, 2);
    assert.deepEqual(mcp.files.get('/big').data, big);

    mcp.calls.length = 0;
    assert.equal((await run(`cp ${volume}/big back`)).stderr, '');
    assert.deepEqual(wasi.readFile('/home/aftertalk/back'), big);
    assert.equal(mcp.calls.filter((c) => c.name === 'afp_read_file').length, 2, 'two parts of 512 KB');

    // A program sees what a file holds that another one still has open.
    const log = `${volume}/log`;
    const shared = await run(`{ echo one; cat ${log} >&2; echo two; } 2>seen > ${log}; echo three >> ${log}; cat seen ${log}`);
    assert.equal(shared.stderr, '');
    assert.equal(shared.stdout, 'one\none\ntwo\nthree\n');

    await run(`printf 0123456789 > n; dd if=/dev/null of=n bs=1 seek=4 2>/dev/null; mv n m; cat m`);
    assert.equal(dec.decode(wasi.readFile('/home/aftertalk/m')), '0123');
  } finally {
    shell.dispose();
  }
});

test('a file that the server refuses is reported', async () => {
  const mcp = createDemoMCPHarness();
  const { wasi, shell, run } = await startShell({ callMCPTool: mcp.callMCPTool });
  try {
    wasi.writeFile('/home/aftertalk/a', new Uint8Array(10));
    await run('aft afp mount AfterTalk "AfterTalk Shared"');
    const copied = await run('cp a "/Volumes/AfterTalk Shared/full"');
    assert.notEqual(copied.exitCode, 0);
    assert.match(copied.stderr, /full/);
    const echoed = await run('echo hi > "/Volumes/AfterTalk Shared/full2" && echo saved');
    assert.match(echoed.stderr, /write error/);
    assert.notEqual(echoed.exitCode, 0);
    assert.doesNotMatch(echoed.stdout, /saved/);
  } finally {
    shell.dispose();
  }
});

test('a program learns that its text was given up, even when the server is well again', async () => {
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(createWasiShim()) });
  let refuse = false;
  const stored = new Map();
  yorefs.mount('/Volumes/Studio', {
    list: async () => [],
    stat: async (p) => (p === '/' ? { type: 'dir', size: 0 } : { type: 'file', size: stored.get(p)?.length ?? 0 }),
    readFile: async (p) => stored.get(p) ?? new Uint8Array(0),
    writeFile: async (p, bytes) => {
      if (refuse) throw new Error('Disk full');
      stored.set(p, bytes);
    },
  }, { volume: 'Studio' });
  const vfs = createYoreFSAdapter(yorefs);
  const write = (name, text) => vfs.write(`/Volumes/Studio/${name}`, 0, enc.encode(text));
  for (const name of ['closed', 'written', 'replaced']) await write(name, 'lost');
  refuse = true;
  await assert.rejects(vfs.sync());
  refuse = false;

  await assert.rejects(vfs.close('/Volumes/Studio/closed'));
  await vfs.close('/Volumes/Studio/closed');
  await assert.rejects(write('written', 'more'));
  await write('written', 'more');
  await vfs.close('/Volumes/Studio/written');
  // Another program that starts the file again has lost nothing.
  await vfs.truncate('/Volumes/Studio/replaced', 0);
  await write('replaced', 'new');
  await vfs.close('/Volumes/Studio/replaced');
  assert.equal(dec.decode(stored.get('/replaced')), 'new');
  await vfs.dispose();
});

test('a volume with changes that cannot be saved stays, and never lands on the local disk', async () => {
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(createWasiShim()) });
  const stored = [];
  let refuse = true;
  const backend = {
    list: async () => [],
    stat: async (p) => (p === '/' ? { type: 'dir', size: 0 } : p === '/log' ? { type: 'file', size: 0 } : null),
    readFile: async () => new Uint8Array(0),
    writeFile: async (p, bytes) => {
      if (refuse) throw new Error('Disk full');
      stored.push([p, dec.decode(bytes)]);
    },
  };
  yorefs.mount('/Volumes/Studio', backend, { volume: 'Studio' });
  const vfs = createYoreFSAdapter(yorefs);
  await vfs.write('/Volumes/Studio/log', 0, enc.encode('one'));
  await assert.rejects(yorefs.unmount('/Volumes/Studio'));
  await assert.rejects(vfs.flush());
  assert.equal(yorefs.listMounts().length, 1);

  // Nothing was lost: it is stored as soon as the server takes it.
  refuse = false;
  assert.equal(await yorefs.unmount('/Volumes/Studio'), true);
  assert.deepEqual(stored, [['/log', 'one']]);

  // Unmounted by force: the write fails instead of making a local file.
  yorefs.mount('/Volumes/Studio', backend, { volume: 'Studio' });
  refuse = true;
  await vfs.write('/Volumes/Studio/log', 0, enc.encode('two'));
  await yorefs.unmount('/Volumes/Studio', { force: true });
  refuse = false;
  await assert.rejects(vfs.close('/Volumes/Studio/log'));
  assert.equal(await yorefs.stat('/Volumes/Studio/log'), null);
  await vfs.dispose();
});

test('aft afp cat shows the whole of a file over 512 KB', async () => {
  const mcp = createDemoMCPHarness();
  const text = 'A line of text\n'.repeat(50_000);
  mcp.files.set('/Long', { type: 'file', data: enc.encode(text) });
  const { shell, run } = await startShell({ callMCPTool: mcp.callMCPTool });
  try {
    const res = await run('aft afp cat AfterTalk "AfterTalk Shared" /Long | wc -c');
    assert.equal(res.stdout.trim(), String(text.length));
  } finally {
    shell.dispose();
  }
});

test('pasted lines all run, one after the other', async () => {
  const { shell, screen } = await startShell();
  try {
    shell.handleInput('echo one | cat\recho two\recho three\rech');
    await until(() => /three\r?\nthree|\nthree\r?\n/.test(screen.text) && shell.line === 'ech', screen.text);
    assert.match(screen.text, /\none\r?\n[^]*\ntwo\r?\n[^]*\nthree\r?\n/);
    assert.equal(shell.line, 'ech');
    shell.handleInput('\x03');

    // A running program still gets what is typed.
    shell.handleInput('cat\r');
    await until(() => shell._currentSink !== shell._ashQueue, 'cat did not start');
    shell.handleInput('typed\r\x04');
    await until(() => shell._atPrompt, 'cat did not end');
    assert.match(screen.text, /typed\r?\ntyped/);
  } finally {
    shell.dispose();
  }
});

test('after exit, commands are answered at once', async () => {
  const { shell, run } = await startShell();
  try {
    const last = run('exit 3');
    const waiting = run('pwd');
    assert.equal((await last).exitCode, 3);
    assert.match((await waiting).stderr, /exited/);
    assert.equal(shell.hasExited, true);
    assert.equal((await run('pwd')).exitCode, 1);
  } finally {
    shell.dispose();
  }
});

test('Tab completion quotes names, and leaves a line that changed meanwhile', async () => {
  const { wasi, yorefs, shell, run } = await startShell();
  const complete = async (typed) => {
    shell.handleInput(`\x03${typed}\t`);
    await new Promise((r) => setTimeout(r, 25));
    return shell.line;
  };
  try {
    const name = "Tom's $HOME `id` 5\" disk";
    wasi.writeFile(`/home/aftertalk/${name}`, enc.encode('content'));
    const quoted = "'Tom'\\''s $HOME `id` 5\" disk'";
    assert.equal(shellQuote(name), quoted);
    for (const typed of ['cat To', "cat 'To", 'cat "Tom\'s', "cat Tom\\'s\\ "]) {
      assert.equal(await complete(typed), `cat ${quoted} `);
    }
    assert.equal((await run(`cat ${quoted}`)).stdout, 'content');

    const readdir = yorefs.readdir.bind(yorefs);
    yorefs.readdir = async (...args) => {
      await new Promise((r) => setTimeout(r, 20));
      return readdir(...args);
    };
    shell.handleInput('\x03cat To\tx');
    await new Promise((r) => setTimeout(r, 60));
    assert.equal(shell.line, 'cat Tox');
  } finally {
    shell.dispose();
  }
});

/** A terminal that understands what the shell prints, `cols` wide. Returns its rows and its cursor. */
function terminal(cols) {
  const rows = [[]];
  let row = 0;
  let col = 0;
  return {
    write(text) {
      for (const [token] of text.matchAll(/\x1b\[[0-9;?]*[A-Za-z]|[^]/gu)) {
        const n = Number(/\d+/.exec(token)?.[0] ?? 1);
        if (token === '\r') col = 0;
        else if (token === '\n') row++;
        else if (token === '\b') col = Math.max(0, Math.min(col, cols - 1) - 1);
        else if (/^\x1b.*A$/.test(token)) row = Math.max(0, row - n);
        else if (/^\x1b.*B$/.test(token)) row = Math.min(rows.length - 1, row + n);
        else if (/^\x1b.*C$/.test(token)) col = Math.min(cols - 1, col + n);
        else if (/^\x1b.*D$/.test(token)) col = Math.max(0, Math.min(col, cols - 1) - n);
        else if (token === '\x1b[J') {
          rows.length = row + 1;
          rows[row].length = Math.min(rows[row].length, col);
        } else if (!token.startsWith('\x1b')) {
          const width = /\p{Emoji_Presentation}/u.test(token) ? 2 : 1;
          if (col + width > cols) {
            col = 0;
            row++;
          }
          while (rows.length <= row) rows.push([]);
          rows[row][col] = token;
          if (width === 2) rows[row][col + 1] = '';
          col += width;
        }
        while (rows.length <= row) rows.push([]);
      }
    },
    text: () => rows.map((r) => Array.from(r, (c) => c ?? ' ').join('')),
    cursor: () => [row, Math.min(col, cols)],
  };
}

test('a command longer than the window is edited in place', async () => {
  const { shell, screen } = await startShell();
  try {
    shell.resize(40, 10);
    const check = (keys) => {
      const term = terminal(40);
      screen.text = '';
      shell._cursorRow = 0;
      shell._paintPrompt();
      const prompt = shell.formatPrompt().replace(/\x1b\[[0-9;]*m/g, '');
      for (const key of keys) shell.handleInput(key);
      term.write(screen.text);
      const width = prompt.length + [...shell.line].length + (shell.line.match(/\p{Emoji_Presentation}/gu)?.length ?? 0);
      assert.equal(term.text().join('').trimEnd(), (prompt + shell.line).trimEnd());
      assert.ok(term.text().length <= Math.floor(width / 40) + 1, 'nothing is left of earlier rows');
      const at = prompt.length + shell.cursor;
      if (!/\p{Emoji_Presentation}/u.test(shell.line)) {
        assert.deepEqual(term.cursor(), [Math.floor(at / 40), at % 40]);
      }
      shell.line = '';
      shell.cursor = 0;
    };
    const left = '\x1b[D';
    const long = `echo ${'abcdefghij'.repeat(9)}`;
    check([...long, '\x7f', '\x7f']);
    check([...long, ...Array(70).fill(left), 'X', 'Y', '\x7f']);
    const toTheEdge = 80 - shell.formatPrompt().replace(/\x1b\[[0-9;]*m/g, '').length;
    check([...'z'.repeat(toTheEdge), '\x7f', 'z']);
    check([...'z'.repeat(toTheEdge), left, left, 'y']);
    check([...'echo 😀 two', left, left, '\x7f']);
  } finally {
    shell.dispose();
  }
});

test('Backspace deletes a whole character in the input of a program', async () => {
  const { wasi, shell, screen } = await startShell();
  try {
    shell.handleInput('cat > u.txt\r');
    await until(() => !shell._atPrompt && shell._currentSink !== shell._ashQueue, 'cat runs');
    for (const key of ['é', '\x7f', 'x', '😀', '\x7f', '\r']) shell.handleInput(key);
    shell.handleInput('\x04');
    await until(() => shell._atPrompt, 'cat ends');
    assert.equal(dec.decode(wasi.readFile('/home/aftertalk/u.txt')), 'x\n');
    assert.ok(screen.text.includes('\b \b\b \b'), 'an emoji is two columns wide');
  } finally {
    shell.dispose();
  }
});

test('what is typed while a program runs is the next command', async () => {
  const { shell, screen } = await startShell();
  try {
    shell.handleInput('(sleep 1)\recho earlier\r');
    await until(() => !shell._atPrompt && shell._currentSink !== shell._ashQueue, 'sleep runs');
    shell.handleInput('echo first\r');
    for (const key of 'echo ty') shell.handleInput(key);
    for (const key of 'ped$((1+1))\recho ha') shell.handleInput(key);
    await until(() => screen.text.includes('typed2'), 'the typed command runs');
    assert.match(screen.text, /\nearlier\r?\n[^]*\nfirst\r?\n[^]*\ntyped2/);
    await until(() => shell._atPrompt && shell.line === 'echo ha', 'the unfinished command can be edited');
  } finally {
    shell.dispose();
  }
});

test('a command from elsewhere waits until the shell is done with what it runs', async () => {
  const { shell, screen } = await startShell();
  try {
    shell.handleInput('sleep 1; echo slept\r');
    await until(() => !shell._atPrompt, 'sleep runs');
    const results = Promise.all(['echo one', '(exit 3)'].map((line) => shell.executeLine(line)));
    assert.doesNotMatch(screen.text, /echo one/);
    const [one, three] = await results;
    assert.equal(one.stdout, 'one\n');
    assert.equal(three.exitCode, 3);
    assert.match(screen.text, /slept[^]*echo one\r?\none/);
    assert.equal(screen.text.match(/echo one/g).length, 1);

    // Neither the rest of a command nor the input of `read` is the place for it.
    shell.handleInput('read answer\r');
    await until(() => shell._atPrompt, 'read waits');
    const two = shell.executeLine('echo two $answer');
    shell.handleInput('yes\r');
    assert.equal((await two).stdout, 'two yes\n');
  } finally {
    shell.dispose();
  }
});

test('a character in two parts of the error output arrives whole', () => {
  let shown = '';
  const filter = new OscMarkerFilter({ onPs1() {}, onPs2() {}, onPass: (b) => { shown += dec.decode(b); } });
  const other = new OscMarkerFilter({ onPs1() {}, onPs2() {}, onPass: () => {} });
  const bytes = enc.encode('Übung: not found');
  filter.feed(bytes.slice(0, 1));
  other.feed(enc.encode('ls'));
  filter.feed(bytes.slice(1));
  assert.equal(shown, 'Übung: not found');
});

test('a pager reads keys though its text comes from a pipe, and ed and bc read whole lines', async () => {
  const { shell } = await startShell();
  try {
    shell.handleInput('seq 200 | less\r');
    await until(() => !shell._ld.canonical, 'less reads keys');
    shell.handleInput('q');
    await until(() => shell._atPrompt, 'q ends less');
    shell.handleInput('bc\r');
    await until(() => !shell._atPrompt && shell._currentSink !== shell._ashQueue, 'bc runs');
    assert.ok(shell._ld.canonical);
    shell.handleInput('\x04');
    await until(() => shell._atPrompt, 'Ctrl-D ends bc');
  } finally {
    shell.dispose();
  }
});

test('cp keeps resource forks and Finder information', async () => {
  const { wasi, yorefs, shell, run } = await startShell();
  const info = new Uint8Array(32);
  info.set(enc.encode('APPLttxt'));
  const fork = enc.encode('a resource fork');
  const metadata = async (path) => {
    const { backend, subPath } = yorefs.resolveMount(path);
    const { finderInfo, resourceFork } = await backend.readMacMetadata(subPath);
    return [dec.decode(finderInfo.slice(0, 8)), dec.decode(resourceFork)];
  };
  try {
    await run('mkdir apps');
    wasi.writeFile('/home/aftertalk/apps/Game', enc.encode('data'));
    wasi.writeFile('/home/aftertalk/plain', enc.encode('plain'));
    await yorefs.setXattr('/home/aftertalk/apps/Game', 'com.apple.FinderInfo', info);
    await yorefs.setXattr('/home/aftertalk/apps/Game', 'com.apple.ResourceFork', fork);

    for (const command of ['cp apps/Game one', 'cp -r apps all', 'mkdir in; find apps -name Game -exec cp {} in/ \\;']) {
      const { stderr, exitCode } = await run(command);
      assert.equal(exitCode, 0, `${command}: ${stderr}`);
    }
    // The second of two files with one name replaces the first.
    await run('mkdir other; echo second > other/Game; mkdir in2; cp apps/Game other/Game in2');
    assert.equal(dec.decode(wasi.readFile('/home/aftertalk/in2/Game')), 'second\n');

    for (const copy of ['one', 'all/Game', 'in/Game']) {
      assert.deepEqual(await metadata(`/home/aftertalk/${copy}`), ['APPLttxt', 'a resource fork'], copy);
      assert.equal(dec.decode(wasi.readFile(`/home/aftertalk/${copy}`)), 'data');
    }
  } finally {
    shell.dispose();
  }
});

test('redirected errors, variables and long output reach their programs', async () => {
  const { shell, run } = await startShell();
  const output = async (line) => {
    const { stdout, stderr } = await run(line);
    assert.equal(stderr, '', line);
    return stdout;
  };
  try {
    assert.match(await output('ls /nope > o 2>&1; cat o'), /nope: No such file/);
    assert.match(await output('ls /nope 2>&1 | cat > p; cat p'), /nope: No such file/);
    assert.match(await output('X=$(ls /nope 2>&1); echo "got $X"'), /^got .*nope: No such file/);

    assert.equal(await output('export FOO=bar; env | grep FOO'), 'FOO=bar\n');
    assert.equal(await output(`BAR=x awk 'BEGIN{print ENVIRON["BAR"]}'`), 'x\n');
    assert.equal(await output('env | grep -c BAR'), '0\n');

    assert.equal(await output('seq 1 100000 > n; X=$(cat n); echo ${#X}'), '588894\n');
  } finally {
    shell.dispose();
  }
});

/** What `line` prints, in a shell of its own. */
async function outputOf(line, limitMs = 10_000) {
  const { shell, run } = await startShell();
  let timer;
  try {
    const late = new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`It never ends: ${line}`)), limitMs);
    });
    const { stdout, stderr } = await Promise.race([run(line), late]);
    return stdout + stderr;
  } finally {
    clearTimeout(timer);
    shell.dispose();
  }
}

test('programs in a group, loop or function use its redirections', async () => {
  const cases = [
    ['echo old > f; (seq 2) > f; cat f', '1\n2\n'],
    ['echo old > f; (seq 2) >> f; cat f', 'old\n1\n2\n'],
    ['{ seq 2; echo x; seq 1; } > f; cat f', '1\n2\nx\n1\n'],
    ['for i in 1 2; do seq $i; done > f; cat f', '1\n1\n2\n'],
    ['g() { seq 2; }; g > f; cat f', '1\n2\n'],
    ['if true; then seq 9 | head -n 2; fi > f; cat f', '1\n2\n'],
    ['{ ls /nope; } 2>/dev/null; echo end', 'end\n'],
    ['{ seq 1; ls /nope; } > f 2>&1; cat f', '1\nls: /nope: No such file or directory\n'],
    ['exec 3> f; seq 2 >&3; (seq 1 >&3); echo x >&3; exec 3>&-; cat f', '1\n2\n1\nx\n'],
    ['exec 3> f; echo g > g; cat < g; cat f', 'g\n'],
    ['{ { seq 2 >&3; echo in; } | wc -l; } 3>&1', '1\n2\n1\n'],
    ['{ cat; } <<X\nhere\nX', 'here\n'],
    // Programs that run at the same time share the place in the file.
    ['{ { sleep 1; seq 2; } | { echo start; cat; } >&2; } 2> f; cat f', 'start\n1\n2\n'],
    ['{ { echo one >&3; sleep 2; echo three >&3; } | { sleep 1; echo two >&3; cat; }; } 3> f; cat f', 'one\ntwo\nthree\n'],
    ['{ { seq 2 >&3; sleep 2; } | { sleep 1; seq 3 >&3; cat; }; } 3> f; cat f', '1\n2\n1\n2\n3\n'],
    ['exec 3> f; { sleep 1; seq 2 >&3; } & echo first >&3; sleep 3; exec 3>&-; cat f', 'first\n1\n2\n'],
    // What one program or `read` leaves is for the next.
    ['seq 3 > f; while read x; do echo "got $x"; cat; done < f', 'got 1\n2\n3\n'],
    ['seq 3 | { read x; echo "got $x"; cat; }', 'got 1\n2\n3\n'],
    ['seq 3 > f; { read x; y=$(cat); echo "[$y]"; } < f', '[2\n3]\n'],
    ['seq 4 > f; { read a; (read b); read c; echo $c; } < f', '3\n'],
  ];
  assert.deepEqual(await Promise.all(cases.map(([line]) => outputOf(line))), cases.map(([, output]) => output));
});

test('programs that read a slow file together get each byte once', async () => {
  const { shell, run } = await startShell();
  try {
    const { read } = shell._vfsAdapter;
    shell._vfsAdapter.read = async (...args) => {
      await new Promise((resolve) => { setTimeout(resolve, 5); });
      return read(...args);
    };
    const { stdout } = await run('seq 1000001 1020000 > f; exec 3< f; cat <&3 > a | cat <&3 > b; cat a b | sort | cmp - f && echo same');
    assert.equal(stdout, 'same\n');
  } finally {
    shell.dispose();
  }
});

test('a pipeline ends when its last stage stops reading', async () => {
  const cases = [
    ['while :; do echo x; done | head -n 1', 'x\n'],
    ['yes | while read x; do echo $x; break; done', 'y\n'],
    ['yes | { read x; echo $x; }', 'y\n'],
    ['yes | head -n 1', 'y\n'],
    // A stage that writes nothing more does its work.
    ['{ sleep 1; seq 1 > f; } | true; cat f', '1\n'],
  ];
  assert.deepEqual(await Promise.all(cases.map(([line]) => outputOf(line))), cases.map(([, output]) => output));
});

test('a program waits while the pipe that it writes to is full', async () => {
  const { shell, run } = await startShell();
  try {
    const before = process.memoryUsage().rss;
    await run('yes | { sleep 2; read x; }');
    assert.ok(process.memoryUsage().rss - before < 100e6);
  } finally {
    shell.dispose();
  }
});

test('/dev/stdout and /dev/stderr are the streams of the command', async () => {
  const cases = [
    ['seq 2 > /dev/stdout', '1\n2\n'],
    ['seq 2 > /dev/stderr', '1\n2\n'],
    ['echo a > /dev/stdout', 'a\n'],
    ['seq 1 | tee /dev/stderr', '1\n1\n'],
    ['seq 2 | cat /dev/stdin', '1\n2\n'],
    ['{ seq 2 > /dev/stdout; } > f; cat f', '1\n2\n'],
    ['seq 1 > /dev/nope', "sh: can't create /dev/nope: Permission denied\n"],
  ];
  assert.deepEqual(await Promise.all(cases.map(([line]) => outputOf(line))), cases.map(([, output]) => output));
});

test('Ctrl-C leaves background commands alone', async () => {
  const { shell, run } = await startShell();
  try {
    await run('(sleep 1; seq 1 > done) &');
    const foreground = run('cat');
    await new Promise((r) => setTimeout(r, 300));
    shell.handleInput('\x03');
    await foreground;
    assert.equal((await run("sleep 2; cat done")).stdout, '1\n');
  } finally {
    shell.dispose();
  }
});
