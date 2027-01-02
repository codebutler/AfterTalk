// vnet.test.mjs
// Comprehensive Node unit tests for AfterTalk's pure-JS userspace virtual
// TCP/IP stack (`scripts/wasm/demo/vnet/`): ARP, ICMP, DHCPv4, DNS, TCP
// (inbound, outbound, loopback, high ISNs), UDP unicast & multicast, and
// MacIP raw IPv4 packet forwarding.
//
// Run with:
//   node --test scripts/wasm/demo/vnet/vnet.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { L2EthernetSwitch } from '../l2-switch.mjs';
import {
  ARP_OP_REPLY,
  ARP_OP_REQUEST,
  ETHERTYPE_ARP,
  ETHERTYPE_IPV4,
  ICMP_ECHO_REPLY,
  ICMP_ECHO_REQUEST,
  IPV4_PROTO_ICMP,
  IPV4_PROTO_TCP,
  IPV4_PROTO_UDP,
  MAC_BROADCAST,
  MAC_ZERO,
  encodeEthernetFrame,
  encodeIpv4Packet,
  formatIpv4,
  formatMac,
  multicastIpToMac,
  parseEthernet,
  parseIpv4,
  parseIpv4Packet,
  parseMac,
} from './codecs.mjs';
import { DHCP_ACK, DHCP_CLIENT_PORT, DHCP_DISCOVER, DHCP_INFORM, DHCP_OFFER, DHCP_RELEASE, DHCP_REQUEST, DHCP_SERVER_PORT } from './dhcp.mjs';
import { DNS_PORT, DNS_TYPE_A, DNS_TYPE_AAAA, DNS_TYPE_PTR, encodeDnsQuery, parseDnsResponse } from './dns.mjs';
import { VirtualTCPIPRouter } from './router.mjs';
import { VirtualTCPConnection } from './tcp.mjs';

const GUEST_MAC = parseMac('b2:11:22:33:44:55');
const GUEST_IP = parseIpv4('10.0.2.100');
const GW_IP = parseIpv4('10.0.2.1');
const enc = new TextEncoder();
const dec = new TextDecoder();

function buildDhcpPacket({ xid, mac, msgType, requestedIp = null, ciaddr = null, hostname = null }) {
  const opts = [53, 1, msgType];
  if (requestedIp) opts.push(50, 4, ...requestedIp);
  if (hostname) {
    const b = enc.encode(hostname);
    opts.push(12, b.byteLength, ...b);
  }
  opts.push(255);
  const buf = new Uint8Array(Math.max(300, 240 + opts.length));
  const view = new DataView(buf.buffer);
  buf[0] = 1; // BOOTREQUEST
  buf[1] = 1; // Ethernet
  buf[2] = 6;
  view.setUint32(4, xid >>> 0, false);
  view.setUint16(10, 0x8000, false); // broadcast flag
  if (ciaddr) buf.set(ciaddr, 12);
  buf.set(mac, 28);
  buf.set([0x63, 0x82, 0x53, 0x63], 236);
  buf.set(opts, 240);
  return buf;
}

function parseDhcpReply(payload) {
  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
  const out = {
    op: payload[0],
    xid: view.getUint32(4, false),
    yiaddr: formatIpv4(payload, 16),
    siaddr: formatIpv4(payload, 20),
    options: {},
  };
  let i = 240;
  while (i < payload.byteLength) {
    const code = payload[i++];
    if (code === 0) continue;
    if (code === 255) break;
    const len = payload[i++];
    out.options[code] = payload.subarray(i, i + len);
    i += len;
  }
  return out;
}

test('ARP resolves gateway 10.0.2.1 and proxy-ARPs for registered MacIP hosts', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const rx = [];
  sw.attach('guest', (f) => rx.push(parseEthernet(f)));

  // 1. ARP Who-Has 10.0.2.1
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: MAC_BROADCAST, src: GUEST_MAC, ethertype: ETHERTYPE_ARP },
    arp: { oper: ARP_OP_REQUEST, sha: GUEST_MAC, spa: GUEST_IP, tha: MAC_ZERO, tpa: GW_IP },
  }));

  assert.equal(rx.length, 1);
  assert.equal(rx[0].arp.oper, ARP_OP_REPLY);
  assert.equal(formatIpv4(rx[0].arp.spa), '10.0.2.1');
  assert.equal(formatMac(rx[0].arp.sha), router.gatewayMacStr);
  assert.equal(formatMac(rx[0].arp.tha), formatMac(GUEST_MAC));

  // 2. ARP Who-Has unregistered 10.0.2.201 -> ignored
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: MAC_BROADCAST, src: GUEST_MAC, ethertype: ETHERTYPE_ARP },
    arp: { oper: ARP_OP_REQUEST, sha: GUEST_MAC, spa: GUEST_IP, tha: MAC_ZERO, tpa: parseIpv4('10.0.2.201') },
  }));
  assert.equal(rx.length, 1);

  // 3. Register MacIP host 10.0.2.201 -> router proxy-ARPs with gateway MAC
  router.registerMacIPHost('10.0.2.201', () => {});
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: MAC_BROADCAST, src: GUEST_MAC, ethertype: ETHERTYPE_ARP },
    arp: { oper: ARP_OP_REQUEST, sha: GUEST_MAC, spa: GUEST_IP, tha: MAC_ZERO, tpa: parseIpv4('10.0.2.201') },
  }));
  assert.equal(rx.length, 2);
  assert.equal(formatIpv4(rx[1].arp.spa), '10.0.2.201');
  assert.equal(formatMac(rx[1].arp.sha), router.gatewayMacStr);
  router.destroy();
});

test('ICMP Echo Request to 10.0.2.1 returns valid Echo Reply', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const rx = [];
  sw.attach('guest', (f) => rx.push(parseEthernet(f)));

  const echoData = new Uint8Array([0x00, 0x42, 0x00, 0x01, 0x61, 0x62, 0x63, 0x64]);
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_ICMP, src: GUEST_IP, dest: GW_IP },
    icmp: { type: ICMP_ECHO_REQUEST, code: 0, data: echoData },
  }));

  assert.equal(rx.length, 1);
  assert.equal(rx[0].icmp.type, ICMP_ECHO_REPLY);
  assert.deepEqual(rx[0].icmp.data, echoData);
  assert.equal(formatIpv4(rx[0].ipv4.src), '10.0.2.1');
  assert.equal(formatIpv4(rx[0].ipv4.dest), '10.0.2.100');
  router.destroy();
});

test('DHCPv4 DISCOVER -> OFFER -> REQUEST -> ACK assigns lease in 10.0.2.100-199 and registers DNS', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const rx = [];
  sw.attach('guest', (f) => rx.push(parseEthernet(f)));

  // DISCOVER
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: MAC_BROADCAST, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: parseIpv4('0.0.0.0'), dest: parseIpv4('255.255.255.255') },
    udp: {
      sport: DHCP_CLIENT_PORT,
      dport: DHCP_SERVER_PORT,
      data: buildDhcpPacket({ xid: 0xdeadbeef, mac: GUEST_MAC, msgType: DHCP_DISCOVER, hostname: 'quadra650' }),
    },
  }));

  assert.equal(rx.length, 1);
  const offer = parseDhcpReply(rx[0].udp.data);
  assert.equal(offer.xid, 0xdeadbeef);
  assert.equal(offer.options[53][0], DHCP_OFFER);
  assert.equal(offer.yiaddr, '10.0.2.100');
  assert.equal(formatIpv4(offer.options[3]), '10.0.2.1'); // router
  assert.equal(formatIpv4(offer.options[6]), '10.0.2.1'); // dns

  // REQUEST
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: MAC_BROADCAST, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: parseIpv4('0.0.0.0'), dest: parseIpv4('255.255.255.255') },
    udp: {
      sport: DHCP_CLIENT_PORT,
      dport: DHCP_SERVER_PORT,
      data: buildDhcpPacket({
        xid: 0xdeadbeef,
        mac: GUEST_MAC,
        msgType: DHCP_REQUEST,
        requestedIp: parseIpv4(offer.yiaddr),
        hostname: 'quadra650',
      }),
    },
  }));

  assert.equal(rx.length, 2);
  const ack = parseDhcpReply(rx[1].udp.data);
  assert.equal(ack.options[53][0], DHCP_ACK);
  assert.equal(ack.yiaddr, '10.0.2.100');
  assert.equal(router.dhcp.getLeases().length, 1);
  assert.equal(router.dns.resolve('quadra650.internal'), '10.0.2.100');
  // A Mac can't take a name of the page's own services.
  router.dns.setGuestRecord('Proxy.internal', '10.0.2.100');
  assert.equal(router.dns.resolve('proxy.internal'), '10.0.2.1');

  // INFORM & RELEASE
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: GUEST_IP, dest: GW_IP },
    udp: {
      sport: DHCP_CLIENT_PORT,
      dport: DHCP_SERVER_PORT,
      data: buildDhcpPacket({ xid: 0x11223344, mac: GUEST_MAC, msgType: DHCP_INFORM, ciaddr: GUEST_IP }),
    },
  }));
  assert.equal(rx.length, 3);
  assert.equal(parseDhcpReply(rx[2].udp.data).options[53][0], DHCP_ACK);

  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: GUEST_IP, dest: GW_IP },
    udp: {
      sport: DHCP_CLIENT_PORT,
      dport: DHCP_SERVER_PORT,
      data: buildDhcpPacket({ xid: 0x55667788, mac: GUEST_MAC, msgType: DHCP_RELEASE, ciaddr: GUEST_IP }),
    },
  }));
  assert.equal(router.dhcp.getLeases().length, 0);
  router.destroy();
});

test('DNS resolves aftertalk.internal, PTR 1.2.0.10.in-addr.arpa, AAAA empty NOERROR, and NXDOMAIN', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const rx = [];
  sw.attach('guest', (f) => rx.push(parseEthernet(f)));

  function queryDns(name, type = DNS_TYPE_A, id = 0x1001) {
    sw.send('guest', encodeEthernetFrame({
      eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
      ipv4: { proto: IPV4_PROTO_UDP, src: GUEST_IP, dest: GW_IP },
      udp: { sport: 53000, dport: DNS_PORT, data: encodeDnsQuery(name, id, type) },
    }));
    return parseDnsResponse(rx[rx.length - 1].udp.data);
  }

  const aRes = queryDns('aftertalk.internal', DNS_TYPE_A, 0x1001);
  assert.equal(aRes.id, 0x1001);
  assert.equal(aRes.rcode, 0);
  assert.equal(aRes.answers.length, 1);
  assert.equal(aRes.answers[0].ip, '10.0.2.1');

  const aaaaRes = queryDns('aftertalk.internal', DNS_TYPE_AAAA, 0x1002);
  assert.equal(aaaaRes.rcode, 0);
  assert.equal(aaaaRes.answers.length, 0);

  const ptrRes = queryDns('1.2.0.10.in-addr.arpa', DNS_TYPE_PTR, 0x1003);
  assert.equal(ptrRes.rcode, 0);
  assert.equal(ptrRes.answers[0].ptr, 'aftertalk.internal');

  const nxRes = queryDns('nonexistent.example', DNS_TYPE_A, 0x1004);
  assert.equal(nxRes.rcode, 3); // NXDOMAIN
  router.destroy();
});

test('TCP inbound handshake, data streaming, high 32-bit ISN, and graceful FIN teardown on 10.0.2.1:8080', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const guestRx = [];
  sw.attach('guest', (f) => guestRx.push(parseEthernet(f)));

  const serverReceived = [];
  let serverClosed = false;
  router.listenTcp(8080, (conn) => {
    conn.onData = (bytes) => {
      serverReceived.push(dec.decode(bytes));
      conn.write(enc.encode('HTTP/1.0 200 OK\r\n\r\nHello Classic Mac'));
      conn.close();
    };
    conn.onClose = () => { serverClosed = true; };
  });

  // Use high ISN > 0x80000000 to verify unsigned modular 32-bit sequence math (Open Transport)
  let guestSeq = 0xf0001000 >>> 0;
  const guestPort = 49200;

  // 1. Guest sends SYN
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: guestPort, dport: 8080, seq: guestSeq, ackn: 0, winsize: 32768, syn: true },
  }));
  guestSeq = (guestSeq + 1) >>> 0;

  assert.equal(guestRx.length, 1);
  const synAck = guestRx[0].tcp;
  assert.equal(synAck.syn, true);
  assert.equal(synAck.ack, true);
  assert.equal(synAck.ackn, guestSeq);

  let serverSeq = (synAck.seq + 1) >>> 0;

  // 2. Guest sends ACK + HTTP GET payload
  const reqBytes = enc.encode('GET http://aftertalk.internal/ HTTP/1.0\r\n\r\n');
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: guestPort, dport: 8080, seq: guestSeq, ackn: serverSeq, winsize: 32768, ack: true, psh: true },
    tcpData: reqBytes,
  }));
  guestSeq = (guestSeq + reqBytes.byteLength) >>> 0;

  assert.equal(serverReceived.join(''), 'GET http://aftertalk.internal/ HTTP/1.0\r\n\r\n');

  // Guest receives ACK + data segment from server
  const dataPkt = guestRx.find((p) => p.tcp && p.tcpData && p.tcpData.byteLength > 0);
  assert.ok(dataPkt, 'Expected TCP data response from 10.0.2.1:8080');
  assert.equal(dec.decode(dataPkt.tcpData), 'HTTP/1.0 200 OK\r\n\r\nHello Classic Mac');
  serverSeq = (dataPkt.tcp.seq + dataPkt.tcpData.byteLength) >>> 0;

  // 3. Guest ACKs response -> server sends delayed FIN
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: guestPort, dport: 8080, seq: guestSeq, ackn: serverSeq, winsize: 32768, ack: true },
  }));

  const finPkt = guestRx.find((p) => p.tcp?.fin);
  assert.ok(finPkt, 'Expected FIN from server after response ACK');

  // 4. Guest sends FIN+ACK -> connection releases cleanly
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: guestPort, dport: 8080, seq: guestSeq, ackn: (finPkt.tcp.seq + 1) >>> 0, winsize: 32768, fin: true, ack: true },
  }));

  assert.equal(serverClosed, true);
  assert.equal(router.tcpConnsById.size, 0);

  // 5. SYN to unbound port :9999 -> RST
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: 49201, dport: 9999, seq: 100, ackn: 0, winsize: 8192, syn: true },
  }));
  const rstPkt = guestRx[guestRx.length - 1];
  assert.equal(rstPkt.tcp.rst, true);
  router.destroy();
});

test('TCP outbound connection resolves ARP, completes 3-way handshake, and streams data', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const guestRx = [];
  sw.attach('guest', (f) => guestRx.push(parseEthernet(f)));

  let connected = false;
  const rxData = [];
  const connId = router.connectTcp('10.0.2.100', 548, {
    onConnect: (ok) => { connected = ok; },
    onData: (b) => rxData.push(dec.decode(b)),
  });
  assert.ok(connId > 0);

  // Router emits ARP Who-Has 10.0.2.100 first because guest MAC isn't cached yet
  assert.equal(guestRx.length, 1);
  assert.equal(guestRx[0].arp.oper, ARP_OP_REQUEST);
  assert.equal(formatIpv4(guestRx[0].arp.tpa), '10.0.2.100');

  // Guest replies to ARP -> router flushes queued SYN immediately
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_ARP },
    arp: { oper: ARP_OP_REPLY, sha: GUEST_MAC, spa: GUEST_IP, tha: router.gatewayMac, tpa: GW_IP },
  }));
  assert.equal(guestRx.length, 2);
  const syn = guestRx[1].tcp;
  assert.equal(syn.syn, true);
  assert.equal(syn.dport, 548);

  // Guest replies SYN+ACK
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: 548, dport: syn.sport, seq: 9000, ackn: (syn.seq + 1) >>> 0, winsize: 32768, syn: true, ack: true },
  }));
  assert.equal(connected, true);

  // Guest sends DSI reply bytes -> router delivers to onData
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
    tcp: { sport: 548, dport: syn.sport, seq: 9001, ackn: (syn.seq + 1) >>> 0, winsize: 32768, ack: true, psh: true },
    tcpData: enc.encode('DSI-OK'),
  }));
  assert.deepEqual(rxData, ['DSI-OK']);
  router.destroy();
});

test('TCP loopback connects to local 10.0.2.1:548 listener seamlessly', async () => {
  const router = new VirtualTCPIPRouter();
  router.listenTcp(548, (srv) => {
    srv.onData = (bytes) => {
      srv.write(enc.encode(`ECHO:${dec.decode(bytes)}`));
      srv.close();
    };
  });

  const got = await new Promise((resolve) => {
    const chunks = [];
    const cid = router.connectTcp('aftertalk.internal', 548, {
      onConnect: (ok) => {
        assert.equal(ok, true);
        router.sendTcp(cid, enc.encode('PING'));
      },
      onData: (b) => chunks.push(dec.decode(b)),
      onClose: () => resolve(chunks.join('')),
    });
  });

  assert.equal(got, 'ECHO:PING');
  router.destroy();
});

test('UDP multicast delivers SLP (224.0.1.22:427) and mDNS (224.0.0.251:5353) datagrams', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const guestRx = [];
  sw.attach('guest', (f) => guestRx.push(parseEthernet(f)));

  const slpReceived = [];
  const sockId = router.openUdp({
    port: 427,
    multicastGroups: ['224.0.1.22', '239.255.255.253'],
    onDatagram: (dg) => slpReceived.push(dg),
  });

  // Guest sends SLPv1 multicast query to 224.0.1.22:427
  const slpMcastIp = parseIpv4('224.0.1.22');
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: multicastIpToMac(slpMcastIp), src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: GUEST_IP, dest: slpMcastIp },
    udp: { sport: 51000, dport: 427, data: enc.encode('SLP-QUERY') },
  }));

  assert.equal(slpReceived.length, 1);
  assert.equal(slpReceived[0].srcIp, '10.0.2.100');
  assert.equal(slpReceived[0].dstIp, '224.0.1.22');
  assert.equal(dec.decode(slpReceived[0].data), 'SLP-QUERY');

  // Router sends mDNS multicast outbound to 224.0.0.251:5353 -> Ethernet multicast MAC 01:00:5e:00:00:fb
  router.sendUdp(sockId, '224.0.0.251', 5353, enc.encode('MDNS-ADV'));
  assert.equal(guestRx.length, 1);
  assert.equal(formatMac(guestRx[0].eth.dest), '01:00:5e:00:00:fb');
  assert.equal(guestRx[0].udp.dport, 5353);
  assert.equal(dec.decode(guestRx[0].udp.data), 'MDNS-ADV');
  router.destroy();
});

test('MacIP raw IPv4 forwarding routes between DDP type 22 host, 10.0.2.1 services, and Ethernet guests', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const ethGuestRx = [];
  sw.attach('eth-guest', (f) => ethGuestRx.push(parseEthernet(f)));

  // Teach router Ethernet guest's MAC via ARP
  sw.send('eth-guest', encodeEthernetFrame({
    eth: { dest: MAC_BROADCAST, src: GUEST_MAC, ethertype: ETHERTYPE_ARP },
    arp: { oper: ARP_OP_REQUEST, sha: GUEST_MAC, spa: GUEST_IP, tha: MAC_ZERO, tpa: GW_IP },
  }));

  const macipIp = parseIpv4('10.0.2.201');
  const macipRx = [];
  router.registerMacIPHost('10.0.2.201', (rawIp) => macipRx.push(parseIpv4Packet(rawIp)));

  // 1. MacIP guest pings 10.0.2.1 over raw IPv4
  router.injectRawIPv4(encodeIpv4Packet({
    ipv4: { proto: IPV4_PROTO_ICMP, src: macipIp, dest: GW_IP },
    icmp: { type: ICMP_ECHO_REQUEST, code: 0, data: new Uint8Array([1, 2, 3, 4]) },
  }));
  assert.equal(macipRx.length, 1);
  assert.equal(macipRx[0].icmp.type, ICMP_ECHO_REPLY);
  assert.equal(formatIpv4(macipRx[0].ipv4.dest), '10.0.2.201');

  // 2. MacIP guest connects via TCP to 10.0.2.1:8080 (Retro Proxy)
  router.listenTcp(8080, (conn) => {
    conn.onData = () => conn.write(enc.encode('RETRO-HTML'));
  });
  router.injectRawIPv4(encodeIpv4Packet({
    ipv4: { proto: IPV4_PROTO_TCP, src: macipIp, dest: GW_IP },
    tcp: { sport: 4000, dport: 8080, seq: 500, ackn: 0, winsize: 8192, syn: true },
  }));
  const synAck = macipRx[macipRx.length - 1];
  assert.equal(synAck.tcp.syn, true);
  assert.equal(synAck.tcp.ack, true);

  router.injectRawIPv4(encodeIpv4Packet({
    ipv4: { proto: IPV4_PROTO_TCP, src: macipIp, dest: GW_IP },
    tcp: { sport: 4000, dport: 8080, seq: 501, ackn: (synAck.tcp.seq + 1) >>> 0, winsize: 8192, ack: true, psh: true },
    tcpData: enc.encode('GET / HTTP/1.0\r\n\r\n'),
  }));
  const httpResp = macipRx.find((p) => p.tcp && p.tcpData && p.tcpData.byteLength > 0);
  assert.ok(httpResp);
  assert.equal(dec.decode(httpResp.tcpData), 'RETRO-HTML');

  // 3. MacIP guest sends UDP datagram to Ethernet guest 10.0.2.100, and Ethernet guest replies back
  const beforeEthCount = ethGuestRx.length;
  router.injectRawIPv4(encodeIpv4Packet({
    ipv4: { proto: IPV4_PROTO_UDP, src: macipIp, dest: GUEST_IP },
    udp: { sport: 7000, dport: 7001, data: enc.encode('FROM-MACIP') },
  }));
  assert.equal(ethGuestRx.length, beforeEthCount + 1);
  assert.equal(dec.decode(ethGuestRx[ethGuestRx.length - 1].udp.data), 'FROM-MACIP');

  const beforeMacipCount = macipRx.length;
  sw.send('eth-guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: GUEST_IP, dest: macipIp },
    udp: { sport: 7001, dport: 7000, data: enc.encode('TO-MACIP') },
  }));
  assert.equal(macipRx.length, beforeMacipCount + 1);
  assert.equal(dec.decode(macipRx[macipRx.length - 1].udp.data), 'TO-MACIP');
  router.destroy();
});

/** A connection from 10.0.2.1:80 with its sent segments, and a guest that answers as `reply` says. */
function guestConnection({ winsize = 32768, mss = 1460 } = {}) {
  const sent = [];
  const conn = new VirtualTCPConnection({
    id: 1, tuple: 't', localIp: GW_IP, localPort: 80, remoteIp: GUEST_IP, remotePort: 5000,
    emitIpv4: (raw) => sent.push(parseIpv4Packet(raw)),
    onRelease: () => {},
  });
  const reply = (fields, data) => conn.process(
    { seq: 101, ackn: conn.sndUna, winsize: 32768, ack: true, ...fields }, data,
  );
  conn.accept({ seq: 100, winsize, options: { mss } });
  reply({ ackn: conn.sndNxt, winsize });
  sent.length = 0;
  return { conn, sent, reply };
}

test('TCP keeps a connection open while the peer acknowledges with a closed window', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { conn, sent, reply } = guestConnection();
  let closed = false;
  conn.onClose = () => { closed = true; };
  const data = new Uint8Array(3000).fill(7);
  conn.write(data);
  const received = sent.splice(0).map((p) => p.tcpData.byteLength);
  reply({ ackn: conn.sndNxt, winsize: 0 });

  // Ten minutes of probes: one byte each, always refused and always acknowledged.
  for (let second = 0; second < 600; second++) {
    t.mock.timers.tick(1000);
    for (const p of sent.splice(0)) {
      assert.equal(p.tcpData.byteLength, 1);
      reply({ winsize: 0 });
    }
  }
  assert.equal(closed, false);

  // The window opens again: the rest arrives at once, without waiting for the next probe.
  reply({ winsize: 700 });
  while (sent.length > 0) {
    const p = sent.shift();
    assert.ok(p.tcpData.byteLength <= 700, 'never more than the window');
    received.push(p.tcpData.byteLength);
    reply({ ackn: p.tcp.seq + p.tcpData.byteLength, winsize: 700 });
  }
  assert.equal(received.reduce((a, b) => a + b, 0), data.byteLength);
  conn.abort();
});

test('TCP keeps two segments on their way, no longer than the peer allows, and repeats both', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { conn, sent, reply } = guestConnection({ mss: 1000 });
  conn.write(new Uint8Array(4500).map((_, i) => i));
  assert.deepEqual(sent.map((p) => p.tcpData.byteLength), [1000, 1000]);

  // The first one got lost, so the peer has thrown the second away.
  sent.length = 0;
  t.mock.timers.tick(600);
  assert.deepEqual(sent.map((p) => p.tcpData.byteLength), [1000, 1000]);
  const received = [];
  while (sent.length > 0) {
    const p = sent.shift();
    received.push(...p.tcpData);
    // Half of a segment can be acknowledged too.
    if (received.length === 1000) reply({ ackn: p.tcp.seq + 500 });
    // As RFC 1122 §4.2.3.2 asks: an answer to every second full segment.
    if (sent.length === 0) reply({ ackn: p.tcp.seq + p.tcpData.byteLength });
  }
  assert.deepEqual(received, Array.from({ length: 4500 }, (_, i) => i & 0xff));
  assert.equal(conn.inFlightBytes, 0);

  // A window with room for one and a half: the second would be a small one.
  reply({ ackn: conn.sndNxt, winsize: 1500 });
  conn.write(new Uint8Array(3000));
  assert.deepEqual(sent.map((p) => p.tcpData.byteLength), [1000]);
  conn.abort();
});

test('TCP gives up on a silent peer with a reset', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { conn, sent } = guestConnection();
  let failed = null;
  conn.onClose = (isError) => { failed = isError; };
  conn.write(enc.encode('hello'));
  t.mock.timers.tick(10_000);
  assert.equal(failed, null, 'a pause of some seconds is no failure');
  for (let i = 0; i < 20 && failed === null; i++) t.mock.timers.tick(30_000);
  assert.equal(failed, true);
  assert.equal(sent.at(-1).tcp.rst, true);
});

test('TCP still receives after closing its own side, and ignores a repeated FIN', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { conn, sent, reply } = guestConnection();
  const received = [];
  let closed = null;
  conn.onData = (bytes) => received.push(dec.decode(bytes));
  conn.onClose = (isError) => { closed = isError; };
  conn.close();
  reply({ ackn: conn.sndNxt });
  t.mock.timers.tick(30_000);
  reply({ ackn: conn.sndNxt }, enc.encode('late'));
  assert.deepEqual(received, ['late']);
  assert.equal(closed, null);
  reply({ seq: 105, ackn: conn.sndNxt, fin: true });
  assert.equal(closed, false);

  const second = guestConnection();
  let ends = 0;
  second.conn.onEnd = () => { ends++; };
  second.reply({ fin: true });
  second.reply({ fin: true });
  assert.equal(ends, 1);
  second.conn.write(enc.encode('answer'));
  assert.equal(dec.decode(second.sent.at(-1).tcpData), 'answer');
  second.conn.abort();
});

test('TCP ends at once when the peer closes too while the FIN still waits for an acknowledgement', () => {
  const { conn, sent, reply } = guestConnection();
  let closed = null;
  conn.onEnd = () => {};
  conn.onClose = (isError) => { closed = isError; };
  conn.write(enc.encode('bye'));
  const unacknowledged = sent.at(-1).tcp.seq;
  conn.close();
  reply({ ackn: unacknowledged, fin: true });
  assert.equal(conn.state, 'close-wait');
  reply({ seq: 102, ackn: conn.sndNxt });
  assert.equal(sent.at(-1).tcp.fin, true);
  assert.equal(conn.state, 'last-ack');
  reply({ seq: 102, ackn: conn.sndNxt });
  assert.equal(conn.state, 'closed');
  assert.equal(closed, false);
});

test('TCP answers a repeated SYN with the same SYN-ACK, and one with another number with a new connection', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const answers = [];
  sw.attach('guest', (f) => answers.push(parseEthernet(f).tcp));
  let accepted = 0;
  router.listenTcp(8080, () => { accepted++; });
  const send = (tcp) => {
    answers.length = 0;
    sw.send('guest', encodeEthernetFrame({
      eth: { dest: router.gatewayMac, src: GUEST_MAC, ethertype: ETHERTYPE_IPV4 },
      ipv4: { proto: IPV4_PROTO_TCP, src: GUEST_IP, dest: GW_IP },
      tcp: { sport: 49300, dport: 8080, ackn: 0, winsize: 32768, ...tcp },
    }));
    return answers.map((a) => ({ syn: a.syn, ack: a.ack, rst: a.rst, seq: a.seq, ackn: a.ackn }));
  };
  const first = send({ seq: 0xffffffff, syn: true });
  assert.equal(first.length, 1);
  assert.deepEqual(send({ seq: 0xffffffff, syn: true }), first);
  assert.equal(accepted, 1);

  send({ seq: 0, ackn: first[0].seq + 1, ack: true });
  assert.deepEqual(send({ seq: 0xffffffff, syn: true }).map((a) => [a.syn, a.ack, a.rst]), [[false, true, false]]);
  assert.equal(accepted, 1);

  send({ seq: 5000, syn: true });
  assert.equal(accepted, 2);
  router.destroy();
});
