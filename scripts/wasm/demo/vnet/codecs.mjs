// codecs.mjs
// Pure-JavaScript Ethernet II, ARP, IPv4, ICMP, UDP, and TCP wire codecs
// for AfterTalk's in-browser virtual TCP/IP stack (`scripts/wasm/demo/vnet/`).
//
// Attribution: Adapted from Yore (`sdk/system/vnet/internal/wan/codecs.ts`),
// which ported the packet layout and Internet checksum logic from v86
// (BSD-2-Clause, © 2012 The v86 contributors, https://github.com/copy/v86).
// Extended here with standalone raw-IPv4 parse/encode helpers for MacIP
// Gateway (DDP type 22) encapsulation and allocation-safe framing (no shared
// scratch buffer aliasing across nested callbacks).

export const ETHERTYPE_IPV4 = 0x0800;
export const ETHERTYPE_ARP = 0x0806;

export const IPV4_PROTO_ICMP = 1;
export const IPV4_PROTO_TCP = 6;
export const IPV4_PROTO_UDP = 17;

export const ICMP_ECHO_REPLY = 0;
export const ICMP_ECHO_REQUEST = 8;

export const ARP_OP_REQUEST = 1;
export const ARP_OP_REPLY = 2;

export const ETH_HEADER_SIZE = 14;
export const IPV4_HEADER_SIZE = 20;
export const UDP_HEADER_SIZE = 8;
export const TCP_HEADER_SIZE = 20;
export const ICMP_HEADER_SIZE = 4;
export const MTU_DEFAULT = 1500;

export const MAC_BROADCAST = new Uint8Array([0xff, 0xff, 0xff, 0xff, 0xff, 0xff]);
export const MAC_ZERO = new Uint8Array([0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
export const IP_ZERO = new Uint8Array([0, 0, 0, 0]);
export const IP_BROADCAST = new Uint8Array([255, 255, 255, 255]);

// ---------------------------------------------------------------------------
// Address formatting & parsing helpers
// ---------------------------------------------------------------------------

/**
 * Formats 6 bytes as lowercase colon-separated hex MAC.
 * @param {Uint8Array} bytes
 * @param {number} [offset=0]
 * @returns {string}
 */
export function formatMac(bytes, offset = 0) {
  let out = '';
  for (let i = 0; i < 6; i++) {
    if (i > 0) out += ':';
    out += bytes[offset + i].toString(16).padStart(2, '0');
  }
  return out;
}

/**
 * Parses a colon- or hyphen-separated MAC address into a 6-byte Uint8Array.
 * @param {string} text
 * @returns {Uint8Array}
 */
export function parseMac(text) {
  const parts = text.trim().split(/[:-]/);
  if (parts.length !== 6) throw new Error(`Invalid MAC address: ${text}`);
  const out = new Uint8Array(6);
  for (let i = 0; i < 6; i++) {
    const val = parseInt(parts[i], 16);
    if (!Number.isInteger(val) || val < 0 || val > 255) {
      throw new Error(`Invalid MAC address: ${text}`);
    }
    out[i] = val;
  }
  return out;
}

/**
 * Formats 4 bytes as dotted-quad IPv4 string.
 * @param {Uint8Array} bytes
 * @param {number} [offset=0]
 * @returns {string}
 */
export function formatIpv4(bytes, offset = 0) {
  return `${bytes[offset]}.${bytes[offset + 1]}.${bytes[offset + 2]}.${bytes[offset + 3]}`;
}

/**
 * Parses a dotted-quad IPv4 string into a 4-byte Uint8Array (or null if invalid).
 * @param {string} text
 * @returns {Uint8Array|null}
 */
export function parseIpv4(text) {
  if (typeof text !== 'string') return null;
  const parts = text.trim().split('.');
  if (parts.length !== 4) return null;
  const out = new Uint8Array(4);
  for (let i = 0; i < 4; i++) {
    if (!/^\d{1,3}$/.test(parts[i])) return null;
    const n = Number(parts[i]);
    if (n < 0 || n > 255) return null;
    out[i] = n;
  }
  return out;
}

/**
 * Converts a 4-byte IPv4 address into an unsigned 32-bit big-endian integer.
 * @param {Uint8Array} bytes
 * @param {number} [offset=0]
 * @returns {number}
 */
export function ipToUint32(bytes, offset = 0) {
  return (
    ((bytes[offset] << 24) |
      (bytes[offset + 1] << 16) |
      (bytes[offset + 2] << 8) |
      bytes[offset + 3]) >>> 0
  );
}

/**
 * Converts an unsigned 32-bit big-endian integer into a 4-byte IPv4 Uint8Array.
 * @param {number} n
 * @returns {Uint8Array}
 */
export function uint32ToIp(n) {
  return new Uint8Array([
    (n >>> 24) & 0xff,
    (n >>> 16) & 0xff,
    (n >>> 8) & 0xff,
    n & 0xff,
  ]);
}

/**
 * Compares two 4-byte IPv4 addresses for equality.
 * @param {Uint8Array} a
 * @param {Uint8Array} b
 * @returns {boolean}
 */
export function ipEquals(a, b) {
  return a[0] === b[0] && a[1] === b[1] && a[2] === b[2] && a[3] === b[3];
}

/**
 * Returns true if `ip` is in IPv4 multicast range `224.0.0.0/4` (RFC 1112).
 * @param {Uint8Array} ip
 * @returns {boolean}
 */
export function isMulticastIp(ip) {
  return (ip[0] & 0xf0) === 0xe0;
}

/**
 * Returns true if `ip` is `255.255.255.255` or directed subnet broadcast.
 * @param {Uint8Array} ip
 * @param {Uint8Array} [subnetBroadcast]
 * @returns {boolean}
 */
export function isBroadcastIp(ip, subnetBroadcast) {
  if (ip[0] === 255 && ip[1] === 255 && ip[2] === 255 && ip[3] === 255) return true;
  if (subnetBroadcast && ipEquals(ip, subnetBroadcast)) return true;
  return false;
}

/**
 * Maps an IPv4 multicast address (224.0.0.0/4) to its IEEE 802.3 Ethernet
 * multicast MAC `01:00:5e:xx:xx:xx` per RFC 1112 §6.4.
 * @param {Uint8Array} ip
 * @returns {Uint8Array}
 */
export function multicastIpToMac(ip) {
  return new Uint8Array([0x01, 0x00, 0x5e, ip[1] & 0x7f, ip[2], ip[3]]);
}

// ---------------------------------------------------------------------------
// RFC 1071 Internet Checksum
// ---------------------------------------------------------------------------

/**
 * Computes the 16-bit one's-complement Internet checksum (RFC 1071 §4.1).
 * @param {Uint8Array} buf
 * @param {number} [offset=0]
 * @param {number} [length=buf.byteLength - offset]
 * @param {number} [initialSum=0]
 * @returns {number}
 */
export function internetChecksum(buf, offset = 0, length = buf.byteLength - offset, initialSum = 0) {
  let sum = initialSum >>> 0;
  const endEven = offset + (length & ~1);
  for (let i = offset; i < endEven; i += 2) {
    sum += (buf[i] << 8) | buf[i + 1];
  }
  if (length & 1) {
    sum += buf[endEven] << 8;
  }
  while (sum >>> 16) {
    sum = (sum & 0xffff) + (sum >>> 16);
  }
  return (~sum) & 0xffff;
}

/**
 * Computes the IPv4 pseudo-header sum for TCP/UDP checksums (RFC 768 / RFC 793).
 * @param {Uint8Array} srcIp
 * @param {Uint8Array} dstIp
 * @param {number} proto
 * @param {number} length
 * @returns {number}
 */
export function ipv4PseudoHeaderSum(srcIp, dstIp, proto, length) {
  return (
    ((srcIp[0] << 8) | srcIp[1]) +
    ((srcIp[2] << 8) | srcIp[3]) +
    ((dstIp[0] << 8) | dstIp[1]) +
    ((dstIp[2] << 8) | dstIp[3]) +
    (proto & 0xff) +
    (length & 0xffff)
  );
}

// ---------------------------------------------------------------------------
// GrowableRingbuffer (adapted from Yore/v86 for TCP send buffering)
// ---------------------------------------------------------------------------

export class GrowableRingbuffer {
  constructor(initialCapacity = 2048, maximumCapacity = 0) {
    const cap = Math.max(16, initialCapacity);
    this.maximumCapacity = maximumCapacity ? Math.max(maximumCapacity, cap) : 0;
    this.tail = 0;
    this.head = 0;
    this.length = 0;
    this.buffer = new Uint8Array(cap);
  }

  write(src) {
    const srcLen = src.byteLength;
    if (srcLen === 0) return;
    const needed = this.length + srcLen;
    let cap = this.buffer.byteLength;
    if (cap < needed) {
      while (cap < needed) cap *= 2;
      if (this.maximumCapacity && cap > this.maximumCapacity) {
        throw new Error('GrowableRingbuffer capacity overflow');
      }
      const next = new Uint8Array(cap);
      this.peek(next);
      this.tail = 0;
      this.head = this.length;
      this.buffer = next;
    }
    const newHead = this.head + srcLen;
    if (newHead > cap) {
      const split = cap - this.head;
      this.buffer.set(src.subarray(0, split), this.head);
      this.buffer.set(src.subarray(split), 0);
    } else {
      this.buffer.set(src, this.head);
    }
    this.head = newHead % cap;
    this.length += srcLen;
  }

  peek(dst) {
    const n = Math.min(this.length, dst.byteLength);
    if (n === 0) return 0;
    const cap = this.buffer.byteLength;
    const newTail = this.tail + n;
    if (newTail > cap) {
      const right = cap - this.tail;
      const left = newTail - cap;
      dst.set(this.buffer.subarray(this.tail), 0);
      dst.set(this.buffer.subarray(0, left), right);
    } else {
      dst.set(this.buffer.subarray(this.tail, newTail), 0);
    }
    return n;
  }

  remove(count) {
    const n = Math.min(Math.max(0, count), this.length);
    if (n > 0) {
      this.tail = (this.tail + n) % this.buffer.byteLength;
      this.length -= n;
    }
    return n;
  }

  clear() {
    this.tail = 0;
    this.head = 0;
    this.length = 0;
  }
}

// ---------------------------------------------------------------------------
// Packet Parsing (Ethernet II + ARP + IPv4 + ICMP + UDP + TCP)
// ---------------------------------------------------------------------------

/**
 * Parses a raw Ethernet II frame (without FCS).
 * @param {Uint8Array} frame
 */
export function parseEthernet(frame) {
  if (!(frame instanceof Uint8Array) || frame.byteLength < ETH_HEADER_SIZE) {
    return null;
  }
  const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  const ethertype = view.getUint16(12, false);
  const out = {
    eth: {
      dest: frame.subarray(0, 6),
      src: frame.subarray(6, 12),
      ethertype,
    },
    arp: null,
    ipv4: null,
    icmp: null,
    udp: null,
    tcp: null,
    tcpData: null,
  };

  const payload = frame.subarray(ETH_HEADER_SIZE);
  if (ethertype === ETHERTYPE_ARP) {
    out.arp = parseArp(payload);
  } else if (ethertype === ETHERTYPE_IPV4) {
    const ipParsed = parseIpv4Packet(payload);
    if (ipParsed) {
      out.ipv4 = ipParsed.ipv4;
      out.icmp = ipParsed.icmp;
      out.udp = ipParsed.udp;
      out.tcp = ipParsed.tcp;
      out.tcpData = ipParsed.tcpData;
    }
  }
  return out;
}

/**
 * Parses an ARP payload (28 bytes for Ethernet/IPv4, RFC 826).
 * @param {Uint8Array} data
 */
export function parseArp(data) {
  if (data.byteLength < 28) return null;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    htype: view.getUint16(0, false),
    ptype: view.getUint16(2, false),
    hlen: data[4],
    plen: data[5],
    oper: view.getUint16(6, false),
    sha: data.subarray(8, 14),
    spa: data.subarray(14, 18),
    tha: data.subarray(18, 24),
    tpa: data.subarray(24, 28),
  };
}

/**
 * Parses a standalone IPv4 packet (no Ethernet header — used by both
 * `parseEthernet` and MacIP DDP type 22 raw IPv4 encapsulation).
 * @param {Uint8Array} data
 */
export function parseIpv4Packet(data) {
  if (!(data instanceof Uint8Array) || data.byteLength < IPV4_HEADER_SIZE) {
    return null;
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const version = (data[0] >> 4) & 0x0f;
  const ihl = data[0] & 0x0f;
  const headerBytes = ihl * 4;
  if (version !== 4 || headerBytes < IPV4_HEADER_SIZE || headerBytes > data.byteLength) {
    return null;
  }
  const totalLen = view.getUint16(2, false);
  const clampedLen = Math.min(data.byteLength, Math.max(headerBytes, totalLen));
  const proto = data[9];
  const flagsAndFrag = view.getUint16(6, false);

  const ipv4 = {
    version,
    ihl,
    tos: data[1],
    len: totalLen,
    id: view.getUint16(4, false),
    flags: (flagsAndFrag >> 13) & 0x07,
    fragOffset: flagsAndFrag & 0x1fff,
    ttl: data[8],
    proto,
    checksum: view.getUint16(10, false),
    src: data.subarray(12, 16),
    dest: data.subarray(16, 20),
    raw: data.subarray(0, clampedLen),
  };

  const payload = data.subarray(headerBytes, clampedLen);
  const out = { ipv4, icmp: null, udp: null, tcp: null, tcpData: null };

  // Do not attempt L4 parsing on non-initial IP fragments.
  if (ipv4.fragOffset !== 0) return out;

  if (proto === IPV4_PROTO_ICMP) {
    out.icmp = parseIcmp(payload);
  } else if (proto === IPV4_PROTO_UDP) {
    out.udp = parseUdp(payload);
  } else if (proto === IPV4_PROTO_TCP) {
    const parsedTcp = parseTcp(payload);
    if (parsedTcp) {
      out.tcp = parsedTcp.tcp;
      out.tcpData = parsedTcp.data;
    }
  }
  return out;
}

function parseIcmp(data) {
  if (data.byteLength < ICMP_HEADER_SIZE) return null;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    type: data[0],
    code: data[1],
    checksum: view.getUint16(2, false),
    data: data.subarray(4),
  };
}

function parseUdp(data) {
  if (data.byteLength < UDP_HEADER_SIZE) return null;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const len = view.getUint16(4, false);
  const payloadEnd = Math.min(data.byteLength, Math.max(UDP_HEADER_SIZE, len));
  return {
    sport: view.getUint16(0, false),
    dport: view.getUint16(2, false),
    len,
    checksum: view.getUint16(6, false),
    data: data.subarray(UDP_HEADER_SIZE, payloadEnd),
  };
}

/** The maximum segment size among the options of a TCP header (RFC 793 §3.1), if there is one. */
function parseMss(options) {
  let i = 0;
  while (i < options.byteLength && options[i] !== 0) { // 0 ends the list.
    if (options[i] === 1) { // Padding has no length.
      i++;
      continue;
    }
    const length = options[i + 1];
    if (!(length >= 2) || i + length > options.byteLength) return undefined;
    if (options[i] === 2 && length === 4) return (options[i + 2] << 8) | options[i + 3];
    i += length;
  }
  return undefined;
}

function parseTcp(data) {
  if (data.byteLength < TCP_HEADER_SIZE) return null;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const doff = (data[12] >> 4) & 0x0f;
  const headerBytes = doff * 4;
  if (headerBytes < TCP_HEADER_SIZE || headerBytes > data.byteLength) return null;
  const flags = data[13];
  return {
    tcp: {
      sport: view.getUint16(0, false),
      dport: view.getUint16(2, false),
      seq: view.getUint32(4, false),
      ackn: view.getUint32(8, false),
      doff,
      winsize: view.getUint16(14, false),
      checksum: view.getUint16(16, false),
      urgent: view.getUint16(18, false),
      fin: (flags & 0x01) !== 0,
      syn: (flags & 0x02) !== 0,
      rst: (flags & 0x04) !== 0,
      psh: (flags & 0x08) !== 0,
      ack: (flags & 0x10) !== 0,
      urg: (flags & 0x20) !== 0,
      ece: (flags & 0x40) !== 0,
      cwr: (flags & 0x80) !== 0,
      options: { mss: parseMss(data.subarray(TCP_HEADER_SIZE, headerBytes)) },
    },
    data: data.subarray(headerBytes),
  };
}

// ---------------------------------------------------------------------------
// Packet Serialization (allocation-safe fresh Uint8Array per packet)
// ---------------------------------------------------------------------------

let nextIpv4Id = 1;

/**
 * Serializes a standalone IPv4 packet (ICMP, UDP, TCP, or raw payload).
 * @param {object} spec
 * @returns {Uint8Array}
 */
export function encodeIpv4Packet(spec) {
  const { ipv4, icmp, udp, tcp, tcpData, rawPayload } = spec;
  let l4Bytes;
  let proto = ipv4.proto;

  if (icmp) {
    proto = IPV4_PROTO_ICMP;
    const len = ICMP_HEADER_SIZE + icmp.data.byteLength;
    l4Bytes = new Uint8Array(len);
    const view = new DataView(l4Bytes.buffer);
    l4Bytes[0] = icmp.type;
    l4Bytes[1] = icmp.code || 0;
    l4Bytes.set(icmp.data, ICMP_HEADER_SIZE);
    view.setUint16(2, internetChecksum(l4Bytes, 0, len, 0), false);
  } else if (udp) {
    proto = IPV4_PROTO_UDP;
    const len = UDP_HEADER_SIZE + udp.data.byteLength;
    l4Bytes = new Uint8Array(len);
    const view = new DataView(l4Bytes.buffer);
    view.setUint16(0, udp.sport, false);
    view.setUint16(2, udp.dport, false);
    view.setUint16(4, len, false);
    l4Bytes.set(udp.data, UDP_HEADER_SIZE);
    const pseudo = ipv4PseudoHeaderSum(ipv4.src, ipv4.dest, IPV4_PROTO_UDP, len);
    const csum = internetChecksum(l4Bytes, 0, len, pseudo);
    view.setUint16(6, csum === 0 ? 0xffff : csum, false);
  } else if (tcp) {
    proto = IPV4_PROTO_TCP;
    const hasMss = Boolean(tcp.options?.mss);
    const headerLen = TCP_HEADER_SIZE + (hasMss ? 4 : 0);
    const payload = tcpData ?? new Uint8Array(0);
    const len = headerLen + payload.byteLength;
    l4Bytes = new Uint8Array(len);
    const view = new DataView(l4Bytes.buffer);
    let flags = 0;
    if (tcp.fin) flags |= 0x01;
    if (tcp.syn) flags |= 0x02;
    if (tcp.rst) flags |= 0x04;
    if (tcp.psh) flags |= 0x08;
    if (tcp.ack) flags |= 0x10;
    if (tcp.urg) flags |= 0x20;
    if (tcp.ece) flags |= 0x40;
    if (tcp.cwr) flags |= 0x80;

    view.setUint16(0, tcp.sport, false);
    view.setUint16(2, tcp.dport, false);
    view.setUint32(4, tcp.seq >>> 0, false);
    view.setUint32(8, tcp.ackn >>> 0, false);
    l4Bytes[12] = (headerLen >> 2) << 4;
    l4Bytes[13] = flags;
    view.setUint16(14, tcp.winsize ?? 65535, false);
    view.setUint16(18, tcp.urgent || 0, false);
    if (hasMss) {
      l4Bytes[20] = 0x02; // MSS option kind
      l4Bytes[21] = 0x04; // MSS option length
      view.setUint16(22, tcp.options.mss, false);
    }
    if (payload.byteLength > 0) {
      l4Bytes.set(payload, headerLen);
    }
    const pseudo = ipv4PseudoHeaderSum(ipv4.src, ipv4.dest, IPV4_PROTO_TCP, len);
    view.setUint16(16, internetChecksum(l4Bytes, 0, len, pseudo), false);
  } else if (rawPayload) {
    l4Bytes = rawPayload;
  } else {
    l4Bytes = new Uint8Array(0);
  }

  const totalLen = IPV4_HEADER_SIZE + l4Bytes.byteLength;
  const pkt = new Uint8Array(totalLen);
  const view = new DataView(pkt.buffer);
  pkt[0] = 0x45; // IPv4, IHL=5 (20 bytes)
  pkt[1] = ipv4.tos || 0;
  view.setUint16(2, totalLen, false);
  const id = ipv4.id ?? (nextIpv4Id = (nextIpv4Id + 1) & 0xffff);
  view.setUint16(4, id, false);
  view.setUint16(6, 0x4000, false); // Don't Fragment
  pkt[8] = ipv4.ttl ?? 64;
  pkt[9] = proto;
  pkt.set(ipv4.src, 12);
  pkt.set(ipv4.dest, 16);
  view.setUint16(10, internetChecksum(pkt, 0, IPV4_HEADER_SIZE, 0), false);
  if (l4Bytes.byteLength > 0) {
    pkt.set(l4Bytes, IPV4_HEADER_SIZE);
  }
  return pkt;
}

/**
 * Wraps an already-encoded payload (ARP or raw IPv4) in an Ethernet II header.
 * @param {{ dest: Uint8Array, src: Uint8Array, ethertype: number }} eth
 * @param {Uint8Array} payload
 * @returns {Uint8Array}
 */
export function wrapEthernet(eth, payload) {
  const frameLen = Math.max(60, ETH_HEADER_SIZE + payload.byteLength);
  const frame = new Uint8Array(frameLen);
  const view = new DataView(frame.buffer);
  frame.set(eth.dest, 0);
  frame.set(eth.src, 6);
  view.setUint16(12, eth.ethertype, false);
  frame.set(payload, ETH_HEADER_SIZE);
  return frame;
}

/**
 * Serializes a complete Ethernet II frame (ARP or IPv4/ICMP/UDP/TCP).
 * Pads short frames to 60 bytes (standard Ethernet minimum payload before FCS).
 * @param {object} spec
 * @returns {Uint8Array}
 */
export function encodeEthernetFrame(spec) {
  const { eth, arp, ipv4 } = spec;
  if (arp) {
    const buf = new Uint8Array(28);
    const view = new DataView(buf.buffer);
    view.setUint16(0, arp.htype ?? 1, false);
    view.setUint16(2, arp.ptype ?? ETHERTYPE_IPV4, false);
    buf[4] = 6;
    buf[5] = 4;
    view.setUint16(6, arp.oper, false);
    buf.set(arp.sha, 8);
    buf.set(arp.spa, 14);
    buf.set(arp.tha, 18);
    buf.set(arp.tpa, 24);
    return wrapEthernet({ ...eth, ethertype: ETHERTYPE_ARP }, buf);
  }
  if (ipv4) {
    const ipBytes = encodeIpv4Packet(spec);
    return wrapEthernet({ ...eth, ethertype: ETHERTYPE_IPV4 }, ipBytes);
  }
  throw new Error('encodeEthernetFrame requires arp or ipv4 spec');
}
