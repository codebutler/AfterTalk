// dhcp.mjs
// Pure-JavaScript RFC 2131 DHCPv4 server for AfterTalk's in-browser virtual
// TCP/IP LAN (`10.0.2.0/24`, gateway `10.0.2.1`, pool `10.0.2.100–10.0.2.199`).
//
// Attribution: Designed to mirror Yore's virtual LAN DHCP config
// (`sdk/system/vnet/internal/config.ts`: `10.0.2.1/24`, `10.0.2.100–10.0.2.199`,
// domain `internal`) in zero-dependency pure ES modules.

import {
  formatIpv4,
  formatMac,
  ipToUint32,
  parseIpv4,
  uint32ToIp,
} from './codecs.mjs';

export const DHCP_SERVER_PORT = 67;
export const DHCP_CLIENT_PORT = 68;

const DHCP_MAGIC_COOKIE = [0x63, 0x82, 0x53, 0x63];

export const DHCP_DISCOVER = 1;
export const DHCP_OFFER = 2;
export const DHCP_REQUEST = 3;
export const DHCP_DECLINE = 4;
export const DHCP_ACK = 5;
export const DHCP_NAK = 6;
export const DHCP_RELEASE = 7;
export const DHCP_INFORM = 8;

const textDecoder = new TextDecoder();
const textEncoder = new TextEncoder();

/**
 * Pure-JS RFC 2131 DHCPv4 server managing dynamic IPv4 leases for Classic Mac
 * Open Transport / MacTCP guests on the browser virtual Ethernet switch.
 */
export class DHCPServer {
  /**
   * @param {object} [options]
   * @param {string} [options.serverIp='10.0.2.1']
   * @param {string} [options.subnetMask='255.255.255.0']
   * @param {string} [options.routerIp='10.0.2.1']
   * @param {string} [options.dnsIp='10.0.2.1']
   * @param {string} [options.domainName='internal']
   * @param {string} [options.poolStart='10.0.2.100']
   * @param {string} [options.poolEnd='10.0.2.199']
   * @param {number} [options.leaseSeconds=86400]
   * @param {((lease: object) => void)|null} [options.onLeaseChange=null]
   */
  constructor(options = {}) {
    this.serverIp = parseIpv4(options.serverIp ?? '10.0.2.1');
    this.subnetMask = parseIpv4(options.subnetMask ?? '255.255.255.0');
    this.routerIp = parseIpv4(options.routerIp ?? '10.0.2.1');
    this.dnsIp = parseIpv4(options.dnsIp ?? '10.0.2.1');
    this.domainName = options.domainName ?? 'internal';
    this.poolStart = ipToUint32(parseIpv4(options.poolStart ?? '10.0.2.100'));
    this.poolEnd = ipToUint32(parseIpv4(options.poolEnd ?? '10.0.2.199'));
    this.leaseSeconds = options.leaseSeconds ?? 86_400;
    this.onLeaseChange = options.onLeaseChange ?? null;

    const net = (ipToUint32(this.serverIp) & ipToUint32(this.subnetMask)) >>> 0;
    const invMask = (~ipToUint32(this.subnetMask)) >>> 0;
    this.broadcastIp = uint32ToIp((net | invMask) >>> 0);

    /** @type {Map<string, { mac: string, ip: string, ipBytes: Uint8Array, hostname: string, state: string, assignedAt: number, expiresAt: number }>} */
    this.leasesByMac = new Map();
    /** @type {Map<string, string>} ipStr -> macStr */
    this.macByIp = new Map();
  }

  /**
   * Parses a DHCPv4 UDP payload (RFC 2131 §2) and returns a reply spec
   * (`{ payload: Uint8Array, broadcast: boolean, yiaddr: Uint8Array, chaddr: Uint8Array, msgType: number }`)
   * or `null` if no reply should be emitted.
   *
   * @param {Uint8Array} data
   * @param {number} [now=Date.now()]
   */
  handleMessage(data, now = Date.now()) {
    if (!(data instanceof Uint8Array) || data.byteLength < 240) return null;
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const op = data[0];
    const htype = data[1];
    const hlen = data[2];
    if (op !== 1 || htype !== 1 || hlen !== 6) return null; // BOOTREQUEST over Ethernet

    // Verify RFC 2131 magic cookie at offset 236..239
    if (
      data[236] !== DHCP_MAGIC_COOKIE[0] ||
      data[237] !== DHCP_MAGIC_COOKIE[1] ||
      data[238] !== DHCP_MAGIC_COOKIE[2] ||
      data[239] !== DHCP_MAGIC_COOKIE[3]
    ) {
      return null;
    }

    const xid = view.getUint32(4, false);
    const flags = view.getUint16(10, false);
    const ciaddr = data.subarray(12, 16);
    const chaddr = data.subarray(28, 34);
    const macStr = formatMac(chaddr);

    // Parse TLV DHCP options starting at offset 240
    let msgType = 0;
    let requestedIp = null;
    let serverId = null;
    let hostname = '';

    let i = 240;
    while (i < data.byteLength) {
      const opt = data[i++];
      if (opt === 0) continue; // Pad
      if (opt === 255) break; // End
      if (i >= data.byteLength) break;
      const len = data[i++];
      if (i + len > data.byteLength) break;
      const val = data.subarray(i, i + len);
      i += len;

      if (opt === 53 && len >= 1) {
        msgType = val[0];
      } else if (opt === 50 && len === 4) {
        requestedIp = val.slice();
      } else if (opt === 54 && len === 4) {
        serverId = val.slice();
      } else if (opt === 12 && len > 0) {
        hostname = textDecoder.decode(val).replace(/[^a-zA-Z0-9._-]/g, '').slice(0, 63);
      }
    }

    // Ignore requests addressed to a different DHCP server
    if (serverId && ipToUint32(serverId) !== ipToUint32(this.serverIp)) {
      return null;
    }

    const forceBroadcast = (flags & 0x8000) !== 0;
    this._pruneExpired(now);

    if (msgType === DHCP_DISCOVER) {
      const lease = this._allocateLease(macStr, requestedIp, hostname, 'offered', now);
      if (!lease) return null;
      return {
        payload: this._buildReply(xid, flags, chaddr, lease.ipBytes, DHCP_OFFER),
        broadcast: true,
        yiaddr: lease.ipBytes,
        chaddr: chaddr.slice(),
        msgType: DHCP_OFFER,
        lease,
      };
    }

    if (msgType === DHCP_REQUEST) {
      const targetIp = requestedIp || (ipToUint32(ciaddr) !== 0 ? ciaddr.slice() : null);
      const existing = this.leasesByMac.get(macStr);
      let lease = null;

      if (targetIp) {
        const ipNum = ipToUint32(targetIp);
        const ipStr = formatIpv4(targetIp);
        const owner = this.macByIp.get(ipStr);
        const inPool = ipNum >= this.poolStart && ipNum <= this.poolEnd;
        if (inPool && (!owner || owner === macStr)) {
          lease = this._allocateLease(macStr, targetIp, hostname, 'bound', now);
        } else if (existing && existing.ip === ipStr) {
          lease = this._allocateLease(macStr, targetIp, hostname, 'bound', now);
        }
      } else if (existing) {
        lease = this._allocateLease(macStr, existing.ipBytes, hostname, 'bound', now);
      }

      if (!lease) {
        return {
          payload: this._buildReply(xid, flags, chaddr, new Uint8Array(4), DHCP_NAK),
          broadcast: true,
          yiaddr: new Uint8Array(4),
          chaddr: chaddr.slice(),
          msgType: DHCP_NAK,
          lease: null,
        };
      }

      this.onLeaseChange?.(lease);
      return {
        payload: this._buildReply(xid, flags, chaddr, lease.ipBytes, DHCP_ACK),
        broadcast: forceBroadcast || ipToUint32(ciaddr) === 0,
        yiaddr: lease.ipBytes,
        chaddr: chaddr.slice(),
        msgType: DHCP_ACK,
        lease,
      };
    }

    if (msgType === DHCP_INFORM) {
      // RFC 2131 §4.3.5: return local configuration parameters without setting yiaddr or lease time.
      const replyIp = ipToUint32(ciaddr) !== 0 ? ciaddr.slice() : new Uint8Array(4);
      return {
        payload: this._buildReply(xid, flags, chaddr, new Uint8Array(4), DHCP_ACK, {
          ciaddr: replyIp,
          includeLeaseTime: false,
        }),
        broadcast: forceBroadcast || ipToUint32(replyIp) === 0,
        yiaddr: replyIp,
        chaddr: chaddr.slice(),
        msgType: DHCP_ACK,
        lease: null,
      };
    }

    if (msgType === DHCP_RELEASE || msgType === DHCP_DECLINE) {
      const existing = this.leasesByMac.get(macStr);
      if (existing) {
        this.leasesByMac.delete(macStr);
        this.macByIp.delete(existing.ip);
        this.onLeaseChange?.(null);
      }
      return null;
    }

    return null;
  }

  /**
   * Returns a JSON-safe array of active DHCP leases.
   */
  getLeases(now = Date.now()) {
    this._pruneExpired(now);
    return Array.from(this.leasesByMac.values()).map((l) => ({
      mac: l.mac,
      ip: l.ip,
      hostname: l.hostname,
      state: l.state,
      assignedAt: l.assignedAt,
      expiresAt: l.expiresAt,
    }));
  }

  lookupIpByMac(macStr) {
    return this.leasesByMac.get(macStr.toLowerCase())?.ip ?? null;
  }

  lookupMacByIp(ipStr) {
    return this.macByIp.get(ipStr) ?? null;
  }

  _pruneExpired(now) {
    for (const [mac, lease] of this.leasesByMac.entries()) {
      if (lease.expiresAt <= now) {
        this.leasesByMac.delete(mac);
        this.macByIp.delete(lease.ip);
      }
    }
  }

  _allocateLease(macStr, requestedIp, hostname, state, now) {
    const existing = this.leasesByMac.get(macStr);
    let chosenBytes = null;

    if (requestedIp) {
      const n = ipToUint32(requestedIp);
      const s = formatIpv4(requestedIp);
      const owner = this.macByIp.get(s);
      if (n >= this.poolStart && n <= this.poolEnd && (!owner || owner === macStr)) {
        chosenBytes = requestedIp.slice();
      }
    }

    if (!chosenBytes && existing) {
      chosenBytes = existing.ipBytes.slice();
    }

    if (!chosenBytes) {
      for (let ipNum = this.poolStart; ipNum <= this.poolEnd; ipNum++) {
        const candidate = uint32ToIp(ipNum);
        const s = formatIpv4(candidate);
        if (!this.macByIp.has(s)) {
          chosenBytes = candidate;
          break;
        }
      }
    }

    if (!chosenBytes) return null;

    if (existing && existing.ip !== formatIpv4(chosenBytes)) {
      this.macByIp.delete(existing.ip);
    }

    const ipStr = formatIpv4(chosenBytes);
    const lease = {
      mac: macStr,
      ip: ipStr,
      ipBytes: chosenBytes,
      hostname: hostname || existing?.hostname || '',
      state,
      assignedAt: now,
      expiresAt: now + this.leaseSeconds * 1000,
    };
    this.leasesByMac.set(macStr, lease);
    this.macByIp.set(ipStr, macStr);
    return lease;
  }

  _buildReply(xid, flags, chaddr, yiaddr, msgType, opts = {}) {
    const includeLeaseTime = opts.includeLeaseTime !== false;
    const ciaddr = opts.ciaddr ?? new Uint8Array(4);
    const options = [];

    // Option 53: DHCP Message Type
    options.push(53, 1, msgType);
    // Option 54: Server Identifier
    options.push(54, 4, ...this.serverIp);

    if (msgType !== DHCP_NAK) {
      if (includeLeaseTime) {
        // Option 51: IP Address Lease Time
        const ls = this.leaseSeconds >>> 0;
        options.push(51, 4, (ls >>> 24) & 0xff, (ls >>> 16) & 0xff, (ls >>> 8) & 0xff, ls & 0xff);
      }
      // Option 1: Subnet Mask
      options.push(1, 4, ...this.subnetMask);
      // Option 3: Router / Default Gateway
      options.push(3, 4, ...this.routerIp);
      // Option 6: Domain Name Server
      options.push(6, 4, ...this.dnsIp);
      // Option 28: Broadcast Address
      options.push(28, 4, ...this.broadcastIp);
      // Option 15: Domain Name
      if (this.domainName) {
        const dom = textEncoder.encode(this.domainName);
        options.push(15, dom.byteLength, ...dom);
      }
    }
    // Option 255: End
    options.push(255);

    const totalLen = Math.max(300, 240 + options.length);
    const buf = new Uint8Array(totalLen);
    const view = new DataView(buf.buffer);
    buf[0] = 2; // BOOTREPLY
    buf[1] = 1; // Ethernet
    buf[2] = 6; // MAC length
    buf[3] = 0; // hops
    view.setUint32(4, xid >>> 0, false);
    view.setUint16(10, flags, false);
    buf.set(ciaddr, 12);
    buf.set(yiaddr, 16);
    buf.set(this.serverIp, 20); // siaddr
    buf.set(chaddr.subarray(0, 6), 28);
    buf.set(DHCP_MAGIC_COOKIE, 236);
    buf.set(options, 240);
    return buf;
  }
}
