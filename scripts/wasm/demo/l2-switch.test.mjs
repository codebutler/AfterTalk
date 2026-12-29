// l2-switch.test.mjs
// Unit tests for the pure-JS IEEE 802.1D L2 learning Ethernet switch used by the
// AfterTalk browser virtual AppleTalk LAN.
//
// Run with:
//   node --test scripts/wasm/demo/l2-switch.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { L2EthernetSwitch, classifyFrame, formatMac } from './l2-switch.mjs';

const MAC_AFTERTALK = [0x02, 0xaf, 0x7a, 0x00, 0x00, 0x01];
const MAC_SYS75 = [0xb2, 0x11, 0x22, 0x33, 0x44, 0x55];
const MAC_MACOS9 = [0xb2, 0xaa, 0xbb, 0xcc, 0xdd, 0xee];
const MAC_BROADCAST = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff];
const MAC_ETHERTALK_MCAST = [0x09, 0x00, 0x07, 0xff, 0xff, 0xff];
const MAC_ZONE_MCAST = [0x09, 0x00, 0x07, 0x00, 0x00, 0x42];

function makeEtherTalkAARP(dst, src, aarpFunc = 3 /* probe */) {
  const f = new Uint8Array(60);
  f.set(dst, 0);
  f.set(src, 6);
  // 802.3 length = 36 (8 SNAP + 28 AARP)
  f[12] = 0x00; f[13] = 0x24;
  // LLC/SNAP: AA AA 03 00 00 00 80 F3
  f.set([0xaa, 0xaa, 0x03, 0x00, 0x00, 0x00, 0x80, 0xf3], 14);
  // AARP header: hw=1, proto=0x809b, hlen=6, plen=4, func
  f.set([0x00, 0x01, 0x80, 0x9b, 0x06, 0x04, (aarpFunc >> 8) & 0xff, aarpFunc & 0xff], 22);
  return f;
}

function makeEtherTalkDDP(dst, src, ddpType = 2 /* NBP */, nbpFunc = 2 /* LkUp */) {
  const f = new Uint8Array(60);
  f.set(dst, 0);
  f.set(src, 6);
  f[12] = 0x00; f[13] = 0x24;
  // LLC/SNAP: AA AA 03 08 00 07 80 9B
  f.set([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b], 14);
  // 13-byte Long DDP header; byte 12 (offset 34) = protocol type
  f[34] = ddpType;
  // First payload byte (offset 35): NBP func nibble
  f[35] = (nbpFunc << 4) | 0x01;
  return f;
}

test('unicast MAC learning switches frames directly without flooding unrelated ports', () => {
  const sw = new L2EthernetSwitch();
  const rxAfterTalk = [];
  const rxSys75 = [];
  const rxMacOS9 = [];

  sw.attach('aftertalk', (f) => rxAfterTalk.push(f));
  sw.attach('sys75', (f) => rxSys75.push(f));
  sw.attach('macos9', (f) => rxMacOS9.push(f));

  // Before MAC_SYS75 is learned, unicast from AfterTalk -> Sys75 floods to sys75 & macos9 (not aftertalk)
  const firstTargets = sw.send('aftertalk', makeEtherTalkDDP(MAC_SYS75, MAC_AFTERTALK, 3));
  assert.deepEqual(firstTargets.sort(), ['macos9', 'sys75']);
  assert.equal(rxAfterTalk.length, 0);
  assert.equal(rxSys75.length, 1);
  assert.equal(rxMacOS9.length, 1);
  assert.equal(sw.stats.unknownUnicastFloods, 1);

  // Sys75 replies to AfterTalk -> switch already learned MAC_AFTERTALK on 'aftertalk' AND now learns MAC_SYS75 on 'sys75'
  const replyTargets = sw.send('sys75', makeEtherTalkDDP(MAC_AFTERTALK, MAC_SYS75, 3));
  assert.deepEqual(replyTargets, ['aftertalk']);
  assert.equal(rxAfterTalk.length, 1);
  assert.equal(rxMacOS9.length, 1); // macos9 did NOT receive unicast reply!

  // Next unicast from AfterTalk -> Sys75 goes ONLY to sys75
  const directTargets = sw.send('aftertalk', makeEtherTalkDDP(MAC_SYS75, MAC_AFTERTALK, 3));
  assert.deepEqual(directTargets, ['sys75']);
  assert.equal(rxSys75.length, 2);
  assert.equal(rxMacOS9.length, 1);
  assert.equal(sw.stats.unknownUnicastFloods, 1);
});

test('broadcast and EtherTalk Phase 2 multicasts flood to all peers except sender', () => {
  const sw = new L2EthernetSwitch();
  const rxA = [];
  const rxB = [];
  const rxC = [];

  sw.attach('a', (f) => rxA.push(f));
  sw.attach('b', (f) => rxB.push(f));
  sw.attach('c', (f) => rxC.push(f));

  // Broadcast ff:ff:ff:ff:ff:ff
  const bcastTargets = sw.send('a', makeEtherTalkAARP(MAC_BROADCAST, MAC_AFTERTALK, 1));
  assert.deepEqual(bcastTargets.sort(), ['b', 'c']);
  assert.equal(rxA.length, 0);
  assert.equal(rxB.length, 1);
  assert.equal(rxC.length, 1);

  // EtherTalk Phase 2 multicast 09:00:07:ff:ff:ff (AARP Probe / NBP LkUp)
  const mcastTargets = sw.send('b', makeEtherTalkDDP(MAC_ETHERTALK_MCAST, MAC_SYS75, 2, 2));
  assert.deepEqual(mcastTargets.sort(), ['a', 'c']);
  assert.equal(rxA.length, 1);
  assert.equal(rxB.length, 1); // never echoed back to sender 'b'
  assert.equal(rxC.length, 2);

  // EtherTalk zone multicast 09:00:07:00:00:42
  const zoneTargets = sw.send('c', makeEtherTalkDDP(MAC_ZONE_MCAST, MAC_MACOS9, 2, 2));
  assert.deepEqual(zoneTargets.sort(), ['a', 'b']);
  assert.equal(sw.stats.broadcastFrames, 1);
  assert.equal(sw.stats.multicastFrames, 2);
  assert.equal(sw.stats.aarpFrames, 1);
  assert.equal(sw.stats.ddpFrames, 2);
  assert.equal(sw.stats.nbpFrames, 2);
});

test('prevents self-echo / hairpin loops when destination MAC is on the sending port', () => {
  const sw = new L2EthernetSwitch();
  const rxA = [];
  const rxB = [];
  sw.attach('a', (f) => rxA.push(f));
  sw.attach('b', (f) => rxB.push(f));

  // Learn MAC_AFTERTALK on port 'a'
  sw.send('a', makeEtherTalkAARP(MAC_ETHERTALK_MCAST, MAC_AFTERTALK, 3));
  assert.equal(rxB.length, 1);

  // Sending a unicast frame addressed to MAC_AFTERTALK from port 'a' must NOT echo or flood
  const loopTargets = sw.send('a', makeEtherTalkDDP(MAC_AFTERTALK, MAC_AFTERTALK, 4));
  assert.deepEqual(loopTargets, []);
  assert.equal(rxA.length, 0);
  assert.equal(rxB.length, 1);
});

test('detach flushes MAC entries for the removed port and prevents stale black-holing', () => {
  const sw = new L2EthernetSwitch();
  const rxA = [];
  const rxB = [];
  const rxC = [];

  sw.attach('a', (f) => rxA.push(f));
  const detachB = sw.attach('b', (f) => rxB.push(f));
  sw.attach('c', (f) => rxC.push(f));

  // Learn MAC_SYS75 on port 'b'
  sw.send('b', makeEtherTalkAARP(MAC_ETHERTALK_MCAST, MAC_SYS75, 3));
  assert.equal(sw.snapshot().macTable[formatMac(new Uint8Array(MAC_SYS75))], 'b');

  // Detach port 'b' -> its MAC table entry must be purged immediately
  detachB();
  assert.equal(sw.snapshot().macTable[formatMac(new Uint8Array(MAC_SYS75))], undefined);

  // Subsequent frame to MAC_SYS75 floods to 'c' (not black-holed to dead port 'b')
  const targets = sw.send('a', makeEtherTalkDDP(MAC_SYS75, MAC_AFTERTALK, 3));
  assert.deepEqual(targets, ['c']);
  assert.equal(rxB.length, 0);
  assert.equal(rxC.length, 2);
});

test('delivered frames are isolated copies and protocol classification identifies AARP/NBP/ATP', () => {
  const sw = new L2EthernetSwitch();
  const received = [];
  sw.attach('a', () => {});
  sw.attach('b', (f) => {
    f[0] = 0x00; // mutate copy
    received.push(f);
  });
  sw.attach('c', (f) => received.push(f));

  const orig = makeEtherTalkDDP(MAC_ETHERTALK_MCAST, MAC_AFTERTALK, 2, 3);
  sw.send('a', orig);
  assert.equal(orig[0], 0x09);
  assert.equal(received[1][0], 0x09); // port 'c' unaffected by port 'b' mutating its copy

  const aarpInfo = classifyFrame(makeEtherTalkAARP(MAC_ETHERTALK_MCAST, MAC_AFTERTALK, 3));
  assert.equal(aarpInfo.kind, 'aarp');
  assert.equal(aarpInfo.aarpFunc, 3);

  const nbpInfo = classifyFrame(orig);
  assert.equal(nbpInfo.kind, 'ddp');
  assert.equal(nbpInfo.ddpType, 2);
  assert.equal(nbpInfo.nbpFunc, 3);
});

function makeEtherTalkATP(dst, src, {
  dstSocket = 128,
  srcSocket = 129,
  ctrl = 0x60, // TReq+XO
  bitmapOrSeq = 0x01,
  tid = 1,
  userBytes = [0, 0, 0, 0],
  body = [],
} = {}) {
  const ddpLen = 13 + 8 + body.length;
  const llcLen = 8 + ddpLen;
  const f = new Uint8Array(Math.max(60, 14 + llcLen));
  f.set(dst, 0);
  f.set(src, 6);
  f[12] = (llcLen >> 8) & 0xff;
  f[13] = llcLen & 0xff;
  // LLC/SNAP: AA AA 03 08 00 07 80 9B
  f.set([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b], 14);
  // Long DDP header (13 bytes at offset 22..34)
  f[22] = (ddpLen >> 8) & 0x03;
  f[23] = ddpLen & 0xff;
  f[32] = dstSocket;
  f[33] = srcSocket;
  f[34] = 3; // ATP
  // ATP header (8 bytes at offset 35..42)
  f[35] = ctrl;
  f[36] = bitmapOrSeq;
  f[37] = (tid >> 8) & 0xff;
  f[38] = tid & 0xff;
  f.set(userBytes, 39);
  if (body.length > 0) f.set(body, 43);
  return f;
}

test('classifies ASP/AFP and PAP over ATP frames and tracks aspAfpFrames / papFrames counters', () => {
  const sw = new L2EthernetSwitch();
  sw.attach('aftertalk', () => {});
  sw.attach('sys75', () => {});

  // ASP GetStatus (TReq, u0=3, u1..u3=0, empty body)
  const aspGetStatus = makeEtherTalkATP(MAC_SYS75, MAC_AFTERTALK, {
    ctrl: 0x40, bitmapOrSeq: 0xff, userBytes: [3, 0, 0, 0],
  });
  assert.equal(classifyFrame(aspGetStatus).atpSubProto, 'asp');
  sw.send('aftertalk', aspGetStatus);

  // ASP OpenSess (TReq+XO, u0=4, u1=WSS, u2..u3=0x0100, empty body)
  const aspOpenSess = makeEtherTalkATP(MAC_SYS75, MAC_AFTERTALK, {
    ctrl: 0x60, bitmapOrSeq: 0x01, userBytes: [4, 130, 0x01, 0x00],
  });
  assert.equal(classifyFrame(aspOpenSess).atpSubProto, 'asp');
  sw.send('aftertalk', aspOpenSess);

  // ASP Command carrying AFP FPLogin (TReq+XO, u0=2, body non-empty)
  const aspCmd = makeEtherTalkATP(MAC_SYS75, MAC_AFTERTALK, {
    ctrl: 0x60, bitmapOrSeq: 0xff, userBytes: [2, 1, 0, 1], body: [18, 0, 0, 0],
  });
  assert.equal(classifyFrame(aspCmd).atpSubProto, 'asp');
  sw.send('aftertalk', aspCmd);

  // ASP Command OK reply (TResp+EOM, CmdResult=0, non-empty body)
  const aspReply = makeEtherTalkATP(MAC_AFTERTALK, MAC_SYS75, {
    ctrl: 0x90, bitmapOrSeq: 0, userBytes: [0, 0, 0, 0], body: [0x01, 0x02, 0x03],
  });
  assert.equal(classifyFrame(aspReply).atpSubProto, 'asp');
  sw.send('sys75', aspReply);

  // PAP SendStatus (TReq, u0=0, u1=8, u2..u3=0, empty body)
  const papSendStatus = makeEtherTalkATP(MAC_AFTERTALK, MAC_SYS75, {
    ctrl: 0x40, bitmapOrSeq: 0x01, userBytes: [0, 8, 0, 0],
  });
  assert.equal(classifyFrame(papSendStatus).atpSubProto, 'pap');
  sw.send('sys75', papSendStatus);

  // PAP OpenConn (TReq+XO, u0=ConnID, u1=1, u2..u3=0, body=[Rw, Quantum=4, Wait=0])
  const papOpenConn = makeEtherTalkATP(MAC_AFTERTALK, MAC_SYS75, {
    ctrl: 0x60, bitmapOrSeq: 0x01, userBytes: [42, 1, 0, 0], body: [131, 4, 0, 0],
  });
  assert.equal(classifyFrame(papOpenConn).atpSubProto, 'pap');
  sw.send('sys75', papOpenConn);

  // PAP Data (TResp+EOM, u0=ConnID, u1=4, u2=1 EOF, u3=0, payload)
  const papData = makeEtherTalkATP(MAC_AFTERTALK, MAC_SYS75, {
    ctrl: 0x90, bitmapOrSeq: 0, userBytes: [42, 4, 1, 0], body: [0x25, 0x21, 0x50, 0x53],
  });
  assert.equal(classifyFrame(papData).atpSubProto, 'pap');
  sw.send('sys75', papData);

  // ZIP-over-ATP on socket 6 must NOT be misclassified as ASP or PAP
  const zipAtp = makeEtherTalkATP(MAC_SYS75, MAC_AFTERTALK, {
    dstSocket: 6, srcSocket: 132, ctrl: 0x40, bitmapOrSeq: 0x01, userBytes: [8, 0, 0, 1],
  });
  assert.equal(classifyFrame(zipAtp).atpSubProto, null);
  sw.send('aftertalk', zipAtp);

  const snap = sw.snapshot();
  assert.equal(snap.stats.atpFrames, 8);
  assert.equal(snap.stats.aspAfpFrames, 4);
  assert.equal(snap.stats.papFrames, 3);
});

test('onTopologyChange fires for port attach, first-seen MAC learning, and port detach', () => {
  const events = [];
  const sw = new L2EthernetSwitch({
    onTopologyChange(ev) {
      events.push(ev);
    },
  });

  const detachA = sw.attach('aftertalk', () => {});
  const detachB = sw.attach('sys75', () => {});
  sw.send('sys75', makeEtherTalkAARP(MAC_BROADCAST, MAC_SYS75));
  // Duplicate frame from the same MAC must not emit a duplicate mac_learned event
  sw.send('sys75', makeEtherTalkAARP(MAC_BROADCAST, MAC_SYS75));
  detachB();
  detachA();

  assert.deepEqual(events, [
    { type: 'port_attached', portId: 'aftertalk' },
    { type: 'port_attached', portId: 'sys75' },
    { type: 'mac_learned', portId: 'sys75', mac: 'b2:11:22:33:44:55' },
    { type: 'port_detached', portId: 'sys75' },
    { type: 'port_detached', portId: 'aftertalk' },
  ]);
});

test('onMirrorFrame passively mirrors unicast EtherTalk DDP between peers without altering L2 targets or stats', () => {
  const mirrored = [];
  const sw = new L2EthernetSwitch({
    onMirrorFrame(fromPortId, toPortIds, frame) {
      mirrored.push({ fromPortId, toPortIds: [...toPortIds], byteLength: frame.byteLength });
    },
  });
  const rxAfterTalk = [];
  const rxSys6 = [];
  const rxSys75 = [];

  sw.attach('aftertalk', (f) => rxAfterTalk.push(f));
  sw.attach('sys6', (f) => rxSys6.push(f));
  sw.attach('sys75', (f) => rxSys75.push(f));

  // Learn MAC_SYS75 and MAC_MACOS9 (used as sys6) on their respective ports via broadcast AARP
  sw.send('sys6', makeEtherTalkAARP(MAC_ETHERTALK_MCAST, MAC_MACOS9, 3));
  sw.send('sys75', makeEtherTalkAARP(MAC_ETHERTALK_MCAST, MAC_SYS75, 3));
  // Broadcast/AARP frames must NOT invoke onMirrorFrame
  assert.equal(mirrored.length, 0);

  // Unicast EtherTalk DDP from sys6 -> sys75: L2 switches ONLY to sys75, NOT aftertalk,
  // while onMirrorFrame fires passively so AfterTalk can observe the third-party flow.
  const targets = sw.send('sys6', makeEtherTalkDDP(MAC_SYS75, MAC_MACOS9, 3));
  assert.deepEqual(targets, ['sys75']);
  assert.equal(rxAfterTalk.length, 2); // Only the 2 earlier AARP multicasts
  assert.equal(rxSys75.length, 2); // 1 AARP + 1 DDP
  assert.equal(sw.stats.perPortRx.aftertalk, 2);
  assert.equal(mirrored.length, 1);
  assert.equal(mirrored[0].fromPortId, 'sys6');
  assert.deepEqual(mirrored[0].toPortIds, ['sys75']);
});
