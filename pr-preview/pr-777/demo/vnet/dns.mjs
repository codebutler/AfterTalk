// dns.mjs
// Pure-JavaScript RFC 1035 DNS server + query/response codec for AfterTalk's
// in-browser virtual TCP/IP stack (`10.0.2.1:53`, local zone `*.internal`).
//
// Attribution: Wire format helpers adapted from Yore's
// `sdk/system/vnet/internal/wan/dns.ts`.

import { formatIpv4, parseIpv4 } from './codecs.mjs';

export const DNS_PORT = 53;
export const DNS_TYPE_A = 1;
export const DNS_TYPE_PTR = 12;
export const DNS_TYPE_AAAA = 28;
export const DNS_TYPE_ANY = 255;
export const DNS_CLASS_IN = 1;

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

/**
 * Encodes a domain name into RFC 1035 length-prefixed labels terminated by 0x00.
 * @param {string} name
 * @returns {Uint8Array}
 */
export function encodeDnsName(name) {
  const trimmed = name.trim().replace(/\.+$/, '');
  const bytes = [];
  if (trimmed.length > 0) {
    for (const label of trimmed.split('.')) {
      const enc = textEncoder.encode(label);
      if (enc.byteLength === 0 || enc.byteLength > 63) continue;
      bytes.push(enc.byteLength, ...enc);
    }
  }
  bytes.push(0);
  return new Uint8Array(bytes);
}

/**
 * Decodes an RFC 1035 domain name (handling compression pointers safely).
 * @param {Uint8Array} buf
 * @param {number} offset
 * @returns {{ name: string, nextOffset: number } | null}
 */
export function decodeDnsName(buf, offset) {
  const labels = [];
  let pos = offset;
  let nextOffset = -1;
  let jumps = 0;

  while (pos < buf.byteLength) {
    const len = buf[pos];
    if (len === 0) {
      if (nextOffset < 0) nextOffset = pos + 1;
      break;
    }
    if ((len & 0xc0) === 0xc0) {
      if (pos + 1 >= buf.byteLength) return null;
      const ptr = ((len & 0x3f) << 8) | buf[pos + 1];
      if (nextOffset < 0) nextOffset = pos + 2;
      pos = ptr;
      jumps++;
      if (jumps > 16) return null; // compression loop guard
      continue;
    }
    pos++;
    if (pos + len > buf.byteLength) return null;
    labels.push(textDecoder.decode(buf.subarray(pos, pos + len)));
    pos += len;
  }

  if (nextOffset < 0) nextOffset = pos;
  return { name: labels.join('.').toLowerCase(), nextOffset };
}

/**
 * Encodes a standard RFC 1035 recursive DNS query for `name`.
 * @param {string} name
 * @param {number} [id=0x1234]
 * @param {number} [qtype=DNS_TYPE_A]
 * @returns {Uint8Array}
 */
export function encodeDnsQuery(name, id = 0x1234, qtype = DNS_TYPE_A) {
  const qname = encodeDnsName(name);
  const out = new Uint8Array(12 + qname.byteLength + 4);
  const view = new DataView(out.buffer);
  view.setUint16(0, id & 0xffff, false);
  view.setUint16(2, 0x0100, false); // RD = 1
  view.setUint16(4, 1, false); // QDCOUNT = 1
  out.set(qname, 12);
  const o = 12 + qname.byteLength;
  view.setUint16(o, qtype, false);
  view.setUint16(o + 2, DNS_CLASS_IN, false);
  return out;
}

/**
 * Parses an RFC 1035 DNS response and extracts A and PTR answers.
 * @param {Uint8Array} resp
 */
export function parseDnsResponse(resp) {
  if (!(resp instanceof Uint8Array) || resp.byteLength < 12) return null;
  const view = new DataView(resp.buffer, resp.byteOffset, resp.byteLength);
  const id = view.getUint16(0, false);
  const flags = view.getUint16(2, false);
  const rcode = flags & 0x000f;
  const qdcount = view.getUint16(4, false);
  const ancount = view.getUint16(6, false);

  let offset = 12;
  const questions = [];
  for (let i = 0; i < qdcount; i++) {
    const decoded = decodeDnsName(resp, offset);
    if (!decoded || decoded.nextOffset + 4 > resp.byteLength) return null;
    const qtype = view.getUint16(decoded.nextOffset, false);
    const qclass = view.getUint16(decoded.nextOffset + 2, false);
    questions.push({ name: decoded.name, qtype, qclass });
    offset = decoded.nextOffset + 4;
  }

  const answers = [];
  for (let i = 0; i < ancount; i++) {
    const decoded = decodeDnsName(resp, offset);
    if (!decoded || decoded.nextOffset + 10 > resp.byteLength) break;
    const type = view.getUint16(decoded.nextOffset, false);
    const cls = view.getUint16(decoded.nextOffset + 2, false);
    const ttl = view.getUint32(decoded.nextOffset + 4, false);
    const rdlength = view.getUint16(decoded.nextOffset + 8, false);
    const rdataStart = decoded.nextOffset + 10;
    if (rdataStart + rdlength > resp.byteLength) break;

    if (type === DNS_TYPE_A && rdlength === 4) {
      answers.push({
        name: decoded.name,
        type,
        class: cls,
        ttl,
        ip: formatIpv4(resp, rdataStart),
      });
    } else if (type === DNS_TYPE_PTR) {
      const ptr = decodeDnsName(resp, rdataStart);
      if (ptr) {
        answers.push({
          name: decoded.name,
          type,
          class: cls,
          ttl,
          ptr: ptr.name,
        });
      }
    }
    offset = rdataStart + rdlength;
  }

  return { id, flags, rcode, questions, answers };
}

/**
 * Pure-JS authoritative local DNS server for the AfterTalk browser virtual LAN.
 */
export class DNSServer {
  /**
   * @param {object} [options]
   * @param {string} [options.gatewayIp='10.0.2.1']
   * @param {Record<string, string>} [options.records]
   * @param {number} [options.defaultTtl=60]
   */
  constructor(options = {}) {
    this.gatewayIp = options.gatewayIp ?? '10.0.2.1';
    this.defaultTtl = options.defaultTtl ?? 60;

    /** @type {Map<string, Uint8Array>} lowercase hostname -> 4-byte IPv4 */
    this.records = new Map();
    const defaults = {
      'aftertalk.internal': this.gatewayIp,
      'gateway.internal': this.gatewayIp,
      'proxy.internal': this.gatewayIp,
      'afp.internal': this.gatewayIp,
      'router.internal': this.gatewayIp,
      'aftertalk.local': this.gatewayIp,
      'localhost': this.gatewayIp,
      ...(options.records || {}),
    };
    for (const [host, ip] of Object.entries(defaults)) {
      this.setRecord(host, ip);
    }
    /** Names of this router's own services. */
    this.ownNames = new Set(this.records.keys());
  }

  /** Registers the name that a guest gave itself. It can't take one of the router's own. */
  setGuestRecord(hostname, ip) {
    if (!this.ownNames.has(hostname.trim().toLowerCase().replace(/\.+$/, ''))) this.setRecord(hostname, ip);
  }

  /**
   * Registers or updates an A record.
   * @param {string} hostname
   * @param {string|Uint8Array} ip
   */
  setRecord(hostname, ip) {
    const normalized = hostname.trim().toLowerCase().replace(/\.+$/, '');
    if (!normalized) return;
    const ipBytes = typeof ip === 'string' ? parseIpv4(ip) : ip;
    if (!ipBytes || ipBytes.byteLength !== 4) return;
    this.records.set(normalized, ipBytes.slice());
  }

  /**
   * Removes an A record.
   * @param {string} hostname
   */
  deleteRecord(hostname) {
    this.records.delete(hostname.trim().toLowerCase().replace(/\.+$/, ''));
  }

  /**
   * Resolves a hostname locally to dotted-quad IPv4 or `null`.
   * @param {string} hostname
   * @returns {string|null}
   */
  resolve(hostname) {
    const normalized = hostname.trim().toLowerCase().replace(/\.+$/, '');
    const exact = this.records.get(normalized);
    if (exact) return formatIpv4(exact);
    // Support bare single-label names inside `.internal` (e.g. `aftertalk` -> `aftertalk.internal`)
    if (!normalized.includes('.')) {
      const qual = this.records.get(`${normalized}.internal`);
      if (qual) return formatIpv4(qual);
    }
    return null;
  }

  /**
   * Processes one raw UDP DNS query payload and returns a serialized RFC 1035
   * DNS response payload (or `null` if malformed).
   * @param {Uint8Array} query
   * @returns {Uint8Array|null}
   */
  handleQuery(query) {
    if (!(query instanceof Uint8Array) || query.byteLength < 12) return null;
    const view = new DataView(query.buffer, query.byteOffset, query.byteLength);
    const id = view.getUint16(0, false);
    const reqFlags = view.getUint16(2, false);
    if ((reqFlags & 0x8000) !== 0) return null; // Ignore responses (QR=1)
    const qdcount = view.getUint16(4, false);
    if (qdcount < 1) return null;

    const decoded = decodeDnsName(query, 12);
    if (!decoded || decoded.nextOffset + 4 > query.byteLength) return null;
    const qname = decoded.name;
    const qtype = view.getUint16(decoded.nextOffset, false);
    const qclass = view.getUint16(decoded.nextOffset + 2, false);
    const questionRaw = query.subarray(12, decoded.nextOffset + 4);

    const rd = reqFlags & 0x0100;
    let rcode = 0; // NOERROR
    const answerChunks = [];

    if (qclass === DNS_CLASS_IN || qclass === DNS_TYPE_ANY) {
      if (qtype === DNS_TYPE_A || qtype === DNS_TYPE_ANY) {
        const ipStr = this.resolve(qname);
        if (ipStr) {
          const ipBytes = parseIpv4(ipStr);
          answerChunks.push(this._encodeARecord(ipBytes));
        } else {
          rcode = 3; // NXDOMAIN
        }
      } else if (qtype === DNS_TYPE_AAAA) {
        // Known IPv4-only local name: return NOERROR with 0 answers (RFC 4074)
        rcode = this.resolve(qname) ? 0 : 3;
      } else if (qtype === DNS_TYPE_PTR) {
        const ptrHost = this._lookupPtr(qname);
        if (ptrHost) {
          answerChunks.push(this._encodePtrRecord(ptrHost));
        } else {
          rcode = 3;
        }
      } else {
        rcode = this.resolve(qname) ? 0 : 3;
      }
    }

    const answerBytesLen = answerChunks.reduce((acc, c) => acc + c.byteLength, 0);
    const out = new Uint8Array(12 + questionRaw.byteLength + answerBytesLen);
    const outView = new DataView(out.buffer);
    outView.setUint16(0, id, false);
    // QR=1 (0x8000) | AA=1 (0x0400) | RD | RA=1 (0x0080) | RCODE
    outView.setUint16(2, 0x8480 | rd | (rcode & 0x0f), false);
    outView.setUint16(4, 1, false); // QDCOUNT
    outView.setUint16(6, answerChunks.length, false); // ANCOUNT
    out.set(questionRaw, 12);

    let off = 12 + questionRaw.byteLength;
    for (const chunk of answerChunks) {
      out.set(chunk, off);
      off += chunk.byteLength;
    }
    return out;
  }

  _encodeARecord(ipBytes) {
    // Pointer 0xC00C points directly to the QNAME at offset 12.
    const rec = new Uint8Array(16);
    const view = new DataView(rec.buffer);
    view.setUint16(0, 0xc00c, false);
    view.setUint16(2, DNS_TYPE_A, false);
    view.setUint16(4, DNS_CLASS_IN, false);
    view.setUint32(6, this.defaultTtl >>> 0, false);
    view.setUint16(10, 4, false);
    rec.set(ipBytes, 12);
    return rec;
  }

  _encodePtrRecord(hostname) {
    const encoded = encodeDnsName(hostname);
    const rec = new Uint8Array(12 + encoded.byteLength);
    const view = new DataView(rec.buffer);
    view.setUint16(0, 0xc00c, false);
    view.setUint16(2, DNS_TYPE_PTR, false);
    view.setUint16(4, DNS_CLASS_IN, false);
    view.setUint32(6, this.defaultTtl >>> 0, false);
    view.setUint16(10, encoded.byteLength, false);
    rec.set(encoded, 12);
    return rec;
  }

  _lookupPtr(qname) {
    const suffix = '.in-addr.arpa';
    if (!qname.endsWith(suffix)) return null;
    const rev = qname.slice(0, -suffix.length).split('.').reverse().join('.');
    if (rev === this.gatewayIp) return 'aftertalk.internal';
    for (const [host, bytes] of this.records.entries()) {
      if (formatIpv4(bytes) === rev) return host;
    }
    return null;
  }
}
