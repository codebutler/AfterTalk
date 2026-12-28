import test from 'node:test';
import assert from 'node:assert/strict';

import { createWasiShim } from '../gui/wasi-shim.js';
import { YoreFS, createWasiVfsBackend, normalizePath } from './yorefs.mjs';
import { BusyBoxShell, WELCOME_BANNER } from './busybox-shell.mjs';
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
