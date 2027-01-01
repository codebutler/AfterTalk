// router.mjs
// Userspace IPv4/ARP/ICMP/DHCP/DNS/TCP/UDP virtual router port attached to
// `L2EthernetSwitch` (`scripts/wasm/demo/l2-switch.mjs`) for AfterTalk's `/demo/`
// browser virtual AppleTalk + TCP/IP LAN.
//
// Gateway identity (matching Yore's `sdk/system/vnet.ts` conventions):
// - Gateway IPv4: `10.0.2.1/24`
// - Gateway MAC:  `52:54:00:af:02:01`
// - DHCPv4 pool:  `10.0.2.100–10.0.2.199`
// - Local DNS:    `aftertalk.internal`, `gateway.internal`, `proxy.internal`, `afp.internal` -> `10.0.2.1`
//
// Supports:
// - Virtual TCP listeners on `10.0.2.1:<port>` (AFP/DSI :548, Retro HTTP Proxy :8080/:1984)
// - Virtual outbound TCP connections to guest Macs `10.0.2.x:<port>` & loopback `10.0.2.1:<port>`
// - Virtual UDP sockets + multicast groups (SLP `224.0.1.22:427` / `239.255.255.253:427`,
//   Bonjour/mDNS `224.0.0.251:5353`, ANA UDP :3283, NTP/UDP :123)
// - Raw IPv4 packet injection & interception for MacIP Gateway (DDP type 22 <-> 10.0.2.x)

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
  MTU_DEFAULT,
  encodeEthernetFrame,
  encodeIpv4Packet,
  formatIpv4,
  formatMac,
  ipEquals,
  ipToUint32,
  isBroadcastIp,
  isMulticastIp,
  multicastIpToMac,
  parseEthernet,
  parseIpv4,
  parseIpv4Packet,
  parseMac,
  uint32ToIp,
  wrapEthernet,
} from './codecs.mjs';
import { DHCPServer, DHCP_CLIENT_PORT, DHCP_SERVER_PORT } from './dhcp.mjs';
import { DNSServer, DNS_PORT } from './dns.mjs';
import { LoopbackTCPConnection, TCP_STATE_CLOSED, TCP_STATE_ESTABLISHED, VirtualTCPConnection } from './tcp.mjs';
import { WISP_PRESETS, WispClient, WispUdpConntrack, validateWispUrl } from './wisp.mjs';

export const DEFAULT_GATEWAY_IP = '10.0.2.1';
export const DEFAULT_GATEWAY_MAC = '52:54:00:af:02:01';
export const DEFAULT_SUBNET_MASK = '255.255.255.0';

/**
 * Returns `true` if `ipBytes` (4-byte IPv4) falls in an RFC 1918 private,
 * loopback, link-local, CGNAT, or unspecified range outside the virtual LAN
 * (`10.0.2.0/24`).
 *
 * Matches `BrowserNetworkAddressClassifier` (`Sources/Utilities/`):
 * - Allows `10.0.2.0/24` (in-browser virtual LAN) and multicast/public IPv4
 * - Rejects `10.0.0.0/8` (except `10.0.2.0/24`), `172.16.0.0/12`, `192.168.0.0/16`,
 *   `127.0.0.0/8`, `169.254.0.0/16`, `100.64.0.0/10`, and `0.0.0.0/8`
 *
 * @param {Uint8Array} ipBytes
 * @returns {boolean}
 */
export function isPrivateOrLocalIpv4(ipBytes) {
  if (!ipBytes || ipBytes.length < 4) return false;
  const a = ipBytes[0];
  const b = ipBytes[1];
  const c = ipBytes[2];
  // In-browser virtual LAN `10.0.2.0/24` is always allowed
  if (a === 10 && b === 0 && c === 2) return false;
  // RFC 1918 `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`
  if (a === 10) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  // Loopback `127.0.0.0/8`, link-local `169.254.0.0/16`, CGNAT `100.64.0.0/10`, unspecified `0.0.0.0/8`
  if (a === 127) return true;
  if (a === 169 && b === 254) return true;
  if (a === 100 && b >= 64 && b <= 127) return true;
  if (a === 0) return true;
  return false;
}

/**
 * Parses a standard RFC 4291 IPv6 literal (with optional `::` compression and
 * IPv4-mapped `::ffff:a.b.c.d` suffix) into 16 bytes, or returns `null`.
 * @param {string} raw
 * @returns {Uint8Array|null}
 */
function parseIpv6Bytes(raw) {
  if (!raw || !raw.includes(':')) return null;
  const parts = raw.split('::');
  if (parts.length > 2) return null;

  const parseSegment = (seg, allowIpv4Tail) => {
    if (!seg) return [];
    const tokens = seg.split(':');
    const words = [];
    for (let i = 0; i < tokens.length; i++) {
      const tok = tokens[i];
      if (!tok) return null;
      if (allowIpv4Tail && i === tokens.length - 1 && tok.includes('.')) {
        const v4 = parseIpv4(tok);
        if (!v4) return null;
        words.push((v4[0] << 8) | v4[1], (v4[2] << 8) | v4[3]);
      } else {
        if (tok.length > 4 || !/^[0-9a-fA-F]+$/.test(tok)) return null;
        words.push(parseInt(tok, 16));
      }
    }
    return words;
  };

  let words;
  if (parts.length === 1) {
    words = parseSegment(parts[0], true);
    if (!words || words.length !== 8) return null;
  } else {
    const head = parseSegment(parts[0], false);
    const tail = parseSegment(parts[1], true);
    if (!head || !tail || head.length + tail.length > 7) return null;
    const zeros = new Array(8 - head.length - tail.length).fill(0);
    words = [...head, ...zeros, ...tail];
  }

  const out = new Uint8Array(16);
  for (let i = 0; i < 8; i++) {
    out[i * 2] = (words[i] >> 8) & 0xff;
    out[i * 2 + 1] = words[i] & 0xff;
  }
  return out;
}

/**
 * Normalizes a host/IP/URL target and returns a clear user-facing error message
 * if it refers to a private, loopback, link-local, CGNAT, ULA, unspecified, or
 * `.local` mDNS address outside the virtual LAN (`10.0.2.0/24` / `*.internal`),
 * or `null` if allowed.
 *
 * @param {string} rawHost
 * @returns {string|null}
 */
export function getPrivateTargetRejectionMessage(rawHost) {
  const trimmed = String(rawHost ?? '').trim();
  if (!trimmed) return null;

  let s = trimmed;
  const schemeIdx = s.indexOf('://');
  if (schemeIdx !== -1) s = s.slice(schemeIdx + 3);
  const pathIdx = s.search(/[/?#]/);
  if (pathIdx !== -1) s = s.slice(0, pathIdx);
  const atIdx = s.lastIndexOf('@');
  if (atIdx !== -1) s = s.slice(atIdx + 1);

  if (s.startsWith('[')) {
    const closeIdx = s.indexOf(']');
    s = closeIdx !== -1 ? s.slice(1, closeIdx) : s.slice(1);
  } else {
    const firstColon = s.indexOf(':');
    if (firstColon !== -1 && s.indexOf(':', firstColon + 1) === -1) {
      const portPart = s.slice(firstColon + 1);
      if (/^\d+$/.test(portPart)) {
        s = s.slice(0, firstColon);
      }
    }
  }
  const pctIdx = s.indexOf('%');
  if (pctIdx !== -1) s = s.slice(0, pctIdx);
  while (s.endsWith('.')) s = s.slice(0, -1);
  const host = s.toLowerCase();
  if (!host) return null;

  // Virtual LAN `.internal` zone is always allowed
  if (host.endsWith('.internal') && host.length > '.internal'.length) return null;

  const reject = () =>
    `Cannot connect to "${trimmed}" from the web demo. ` +
    'Web browsers cannot access private or local network addresses outside the in-browser virtual LAN (10.0.2.0/24). ' +
    'To connect to Macs on your home or office network, download the native AfterTalk app for macOS or Linux.';

  // Loopback & mDNS `.local` hostnames
  if (host === 'localhost' || host.endsWith('.localhost')) return reject();
  if (host.endsWith('.local') && host.length > '.local'.length) return reject();

  // IPv4 literal
  const v4 = parseIpv4(host);
  if (v4) {
    return isPrivateOrLocalIpv4(v4) ? reject() : null;
  }

  // IPv6 literal (`::1`, `::`, `fe80::/10`, `fc00::/7`, `::ffff:a.b.c.d`)
  const v6 = parseIpv6Bytes(host);
  if (v6) {
    let prefixZero = true;
    for (let i = 0; i < 15; i++) {
      if (v6[i] !== 0) { prefixZero = false; break; }
    }
    if (prefixZero && (v6[15] === 0 || v6[15] === 1)) return reject();
    let isMapped = true;
    for (let i = 0; i < 10; i++) {
      if (v6[i] !== 0) { isMapped = false; break; }
    }
    if (isMapped && v6[10] === 0xff && v6[11] === 0xff) {
      return isPrivateOrLocalIpv4(v6.subarray(12, 16)) ? reject() : null;
    }
    if (v6[0] === 0xfe && (v6[1] & 0xc0) === 0x80) return reject();
    if ((v6[0] & 0xfe) === 0xfc) return reject();
  }

  return null;
}

/**
 * Pure-JS userspace IPv4/TCP/UDP/DHCP/DNS router plugged into `L2EthernetSwitch`.
 */
export class VirtualTCPIPRouter {
  /**
   * @param {object} [options]
   * @param {string} [options.gatewayIp='10.0.2.1']
   * @param {string} [options.gatewayMac='52:54:00:af:02:01']
   * @param {string} [options.subnetMask='255.255.255.0']
   * @param {string} [options.dhcpStart='10.0.2.100']
   * @param {string} [options.dhcpEnd='10.0.2.199']
   * @param {number} [options.mtu=1500]
   * @param {((frame: Uint8Array) => void)|null} [options.onSendEthernet=null]
   */
  constructor(options = {}) {
    this.gatewayIpStr = options.gatewayIp ?? DEFAULT_GATEWAY_IP;
    this.gatewayIp = parseIpv4(this.gatewayIpStr);
    this.gatewayMacStr = options.gatewayMac ?? DEFAULT_GATEWAY_MAC;
    this.gatewayMac = parseMac(this.gatewayMacStr);
    this.subnetMaskStr = options.subnetMask ?? DEFAULT_SUBNET_MASK;
    this.subnetMask = parseIpv4(this.subnetMaskStr);
    this.mtu = options.mtu ?? MTU_DEFAULT;
    // How long a relay stream may be silent after the guest has closed its side.
    this.halfCloseGraceMs = options.halfCloseGraceMs ?? 2000;

    const net = (ipToUint32(this.gatewayIp) & ipToUint32(this.subnetMask)) >>> 0;
    const invMask = (~ipToUint32(this.subnetMask)) >>> 0;
    this.networkUint32 = net;
    this.maskUint32 = ipToUint32(this.subnetMask);
    this.broadcastIp = uint32ToIp((net | invMask) >>> 0);
    this.broadcastIpStr = formatIpv4(this.broadcastIp);

    this.onSendEthernet = options.onSendEthernet ?? null;
    this._detachSwitch = null;

    this.dns = new DNSServer({ gatewayIp: this.gatewayIpStr });
    this.dhcp = new DHCPServer({
      serverIp: this.gatewayIpStr,
      subnetMask: this.subnetMaskStr,
      routerIp: this.gatewayIpStr,
      dnsIp: this.gatewayIpStr,
      poolStart: options.dhcpStart ?? '10.0.2.100',
      poolEnd: options.dhcpEnd ?? '10.0.2.199',
      onLeaseChange: (lease) => {
        if (lease?.hostname) {
          this.dns.setGuestRecord(`${lease.hostname}.internal`, lease.ip);
        }
      },
    });

    /** @type {Map<string, { mac: Uint8Array, lastSeen: number }>} ipStr -> MAC */
    this.arpTable = new Map();
    /** @type {Map<string, Array<{ pkt: Uint8Array, queuedAt: number }>>} pending IPv4 packets awaiting ARP */
    this.pendingArpQueue = new Map();

    /** @type {Map<number, { id: number, port: number, onAccept: Function }>} */
    this.tcpListenersById = new Map();
    /** @type {Map<number, { id: number, port: number, onAccept: Function }>} */
    this.tcpListenersByPort = new Map();
    /** @type {Map<number, VirtualTCPConnection|LoopbackTCPConnection>} */
    this.tcpConnsById = new Map();
    /** @type {Map<string, VirtualTCPConnection>} */
    this.tcpConnsByTuple = new Map();

    /** @type {Map<number, { id: number, port: number, multicastGroups: Set<string>, onDatagram: Function }>} */
    this.udpSockets = new Map();

    /** @type {Map<string, (rawIpPacket: Uint8Array) => void>} ipStr -> MacIP callback */
    this.macipHosts = new Map();

    this._nextListenerId = 1;
    this._nextConnId = 1;
    this._nextUdpId = 1;
    this._nextEphemeralPort = 49152;

    /** Opt-in Wisp v1/v2 outbound TCP/UDP uplink (disabled by default for offline/CI determinism). */
    this.wisp = null;

    this.stats = {
      ethRx: 0,
      ethTx: 0,
      arpRequests: 0,
      arpReplies: 0,
      icmpEchoReplies: 0,
      dhcpMessages: 0,
      dnsQueries: 0,
      dnsForwarded: 0,
      tcpAccepted: 0,
      tcpOutbound: 0,
      udpRx: 0,
      udpTx: 0,
      macipRx: 0,
      macipTx: 0,
      wispTcpStreams: 0,
      wispUdpStreams: 0,
      wispPrivateBlocked: 0,
    };
  }

  /**
   * Attaches this virtual router as a port on an `L2EthernetSwitch`.
   * @param {import('../l2-switch.mjs').L2EthernetSwitch} ethSwitch
   * @param {string} [portId='vnet-router']
   * @returns {() => void}
   */
  attachToSwitch(ethSwitch, portId = 'vnet-router') {
    if (this._detachSwitch) this._detachSwitch();
    this.onSendEthernet = (frame) => {
      this.stats.ethTx++;
      ethSwitch.send(portId, frame);
    };
    this._detachSwitch = ethSwitch.attach(portId, (frame) => {
      this.handleEthernetFrame(frame);
    });
    return () => {
      this._detachSwitch?.();
      this._detachSwitch = null;
    };
  }

  /**
   * Cleans up all listeners, connections, timers, and switch attachment.
   */
  destroy() {
    this.disableWisp();
    for (const conn of Array.from(this.tcpConnsById.values())) {
      conn.abort();
    }
    this.tcpListenersById.clear();
    this.tcpListenersByPort.clear();
    this.udpSockets.clear();
    this.macipHosts.clear();
    this._detachSwitch?.();
    this._detachSwitch = null;
  }

  // -------------------------------------------------------------------------
  // Opt-In Wisp v1/v2 Outbound TCP/UDP Uplink (off by default)
  // -------------------------------------------------------------------------

  /**
   * Enables outbound TCP/UDP internet routing via a Wisp v1/v2 WebSocket relay.
   * Off by default so offline/CI tests never contact external relays.
   *
   * @param {object} opts
   * @param {string} opts.url Wisp relay URL (`ws://`/`wss://`) or preset (`mercury`/`anura`)
   * @param {1|2} [opts.wispVersion=1]
   * @param {{ username: string, password: string }|null} [opts.auth=null]
   * @param {string} [opts.dnsUpstream='1.1.1.1']
   * @param {number} [opts.idleMs=30000]
   * @param {number} [opts.reconnectMs=10000]
   * @param {(url: string, subprotocols?: string[]) => object} [opts.connect]
   * @param {{ set: Function, clear: Function }} [opts.timers]
   * @param {() => number} [opts.now]
   * @param {(ready: boolean) => void} [opts.onReady]
   */
  enableWisp(opts) {
    const checked = validateWispUrl(opts?.url);
    if (!checked.ok) {
      throw new Error(checked.error);
    }
    this.disableWisp();

    const wispVersion = opts.wispVersion ?? checked.preset?.wispVersion ?? 1;
    const dnsUpstream = opts.dnsUpstream ?? '1.1.1.1';
    const idleMs = opts.idleMs ?? 30_000;
    const presetId = checked.preset?.id
      ?? Object.values(WISP_PRESETS).find((p) => p.url === checked.url)?.id
      ?? null;

    const client = new WispClient({
      url: checked.url,
      wispVersion,
      auth: opts.auth ?? null,
      reconnectMs: opts.reconnectMs,
      connect: opts.connect,
      timers: opts.timers,
      onReady: opts.onReady,
      onStateChange: opts.onStateChange,
    });

    const udpConntrack = new WispUdpConntrack({
      openUdpStream: (host, port) => {
        this.stats.wispUdpStreams++;
        return client.open('udp', host, port);
      },
      deliverReply: (flow, replyBytes) => {
        if (flow.hostSockId) {
          const sock = this.udpSockets.get(flow.hostSockId);
          sock?.onDatagram?.({
            srcIp: flow.dstIpStr,
            srcPort: flow.dstPort,
            dstIp: this.gatewayIpStr,
            dstPort: flow.srcPort,
            data: replyBytes.slice(),
          });
          return;
        }
        const replyPkt = encodeIpv4Packet({
          ipv4: { proto: IPV4_PROTO_UDP, src: flow.dstIp, dest: flow.srcIp },
          udp: { sport: flow.dstPort, dport: flow.srcPort, data: replyBytes },
        });
        this._transmitIpv4(replyPkt, flow.srcIp, flow.srcMac ?? null);
      },
      now: opts.now,
      idleMs,
    });

    const reapMs = Math.max(1000, Math.floor(idleMs / 2));
    const reapTimer = setInterval(() => udpConntrack.reap(), reapMs);
    reapTimer.unref?.();

    this.wisp = {
      url: checked.url,
      presetId,
      wispVersion,
      dnsUpstream,
      dnsOverTcp: checked.preset?.udp === false,
      client,
      udpConntrack,
      reapTimer,
      guestTcpFlows: new Set(),
      hostTcpConns: new Set(),
    };
    return this.wispStatus();
  }

  /**
   * Disables the Wisp uplink and tears down all active Wisp streams cleanly.
   */
  disableWisp() {
    if (!this.wisp) return;
    const w = this.wisp;
    this.wisp = null;
    clearInterval(w.reapTimer);
    w.udpConntrack.clear();
    for (const conn of Array.from(w.guestTcpFlows)) {
      conn.abort();
    }
    for (const conn of Array.from(w.hostTcpConns)) {
      conn.close();
    }
    w.client.destroy();
  }

  /**
   * Returns JSON-safe Wisp uplink status.
   */
  wispStatus() {
    if (!this.wisp) {
      return {
        enabled: false,
        state: 'off',
        url: '',
        presetId: null,
        connected: false,
        protocolVersion: null,
        motd: null,
        tcpFlows: 0,
        udpFlows: 0,
      };
    }
    return {
      enabled: true,
      state: this.wisp.client.connectionState,
      url: this.wisp.url,
      presetId: this.wisp.presetId,
      connected: this.wisp.client.connected,
      protocolVersion: this.wisp.client.protocolVersion,
      motd: this.wisp.client.serverMotd,
      tcpFlows: this.wisp.guestTcpFlows.size + this.wisp.hostTcpConns.size,
      udpFlows: this.wisp.udpConntrack.size,
    };
  }

  _isOnLan(ipBytes) {
    return ((ipToUint32(ipBytes) & this.maskUint32) >>> 0) === this.networkUint32;
  }

  _isForwardableOffLan(ipBytes) {
    if (!ipBytes || ipBytes.length < 4) return false;
    if (this._isOnLan(ipBytes)) return false;
    // Refuse to forward multicast/broadcast/reserved (`>= 224`) or private/loopback/
    // link-local/CGNAT/unspecified IPv4 ranges off-LAN to a public Wisp relay.
    if (ipBytes[0] >= 224 || isPrivateOrLocalIpv4(ipBytes)) return false;
    return true;
  }

  // -------------------------------------------------------------------------
  // Host Virtual Socket API (called by WASI bridge or JS callers)
  // -------------------------------------------------------------------------

  /**
   * Opens a virtual TCP listener on `10.0.2.1:<port>`.
   * @param {number} port
   * @param {(conn: VirtualTCPConnection|LoopbackTCPConnection) => void} onAccept
   * @returns {number} listenerId (or -1 if port invalid/in use)
   */
  listenTcp(port, onAccept) {
    const p = Number(port) | 0;
    if (p <= 0 || p > 65535 || typeof onAccept !== 'function') return -1;
    if (this.tcpListenersByPort.has(p)) return -1;
    const id = this._nextListenerId++;
    const rec = { id, port: p, onAccept };
    this.tcpListenersById.set(id, rec);
    this.tcpListenersByPort.set(p, rec);
    return id;
  }

  /**
   * Closes a virtual TCP listener by ID.
   * @param {number} listenerId
   */
  unlistenTcp(listenerId) {
    const rec = this.tcpListenersById.get(listenerId);
    if (!rec) return false;
    this.tcpListenersById.delete(listenerId);
    this.tcpListenersByPort.delete(rec.port);
    return true;
  }

  /**
   * Opens an outbound virtual TCP connection from `10.0.2.1` to `dstHost:dstPort`.
   * Resolves local DNS names (`aftertalk.internal`, etc.) and supports loopback
   * connections to local listeners (`10.0.2.1` / `127.0.0.1`) as well as guest
   * Macs on Ethernet or MacIP.
   *
   * @param {string} dstHost
   * @param {number} dstPort
   * @param {{ onConnect?: (ok: boolean) => void, onData?: (bytes: Uint8Array) => void, onClose?: (isError: boolean) => void }} callbacks
   * @returns {number} connId (or -1 if unresolvable)
   */
  connectTcp(dstHost, dstPort, callbacks = {}) {
    const port = Number(dstPort) | 0;
    if (port <= 0 || port > 65535) return -1;

    const rawHost = dstHost.trim();
    if (!rawHost) return -1;

    // Never forward private/local/loopback/link-local/ULA/.local targets off-LAN
    // (whether or not a public Wisp uplink is active).
    const blockedReason = getPrivateTargetRejectionMessage(rawHost);
    if (blockedReason) {
      this.stats.wispPrivateBlocked++;
      callbacks.onError?.(new Error(blockedReason));
      return -1;
    }

    let ipStr = rawHost;
    let parsedIp = parseIpv4(ipStr);
    if (!parsedIp) {
      const resolved = this.dns.resolve(ipStr);
      if (resolved) {
        ipStr = resolved;
        parsedIp = parseIpv4(ipStr);
      }
    }

    // Off-LAN IPv4 or external hostname -> route directly through Wisp TCP uplink when enabled!
    if ((!parsedIp || this._isForwardableOffLan(parsedIp)) && this.wisp) {
      const id = this._nextConnId++;
      const wispRef = this.wisp;
      const stream = wispRef.client.open('tcp', rawHost, port);
      this.stats.tcpOutbound++;
      this.stats.wispTcpStreams++;

      const wispConn = {
        id,
        localPort: 0,
        remoteIpStr: rawHost,
        remotePort: port,
        state: TCP_STATE_ESTABLISHED,
        txBytes: 0,
        rxBytes: 0,
        onConnect: callbacks.onConnect ?? null,
        onData: callbacks.onData ?? null,
        onClose: callbacks.onClose ?? null,
        _closed: false,
        write: (data) => {
          if (wispConn._closed || !data?.byteLength) return;
          wispConn.txBytes += data.byteLength;
          stream.send(data);
        },
        close: () => {
          if (wispConn._closed) return;
          wispConn._closed = true;
          wispConn.state = TCP_STATE_CLOSED;
          this.tcpConnsById.delete(id);
          wispRef.hostTcpConns.delete(wispConn);
          stream.closeWhenSent();
          queueMicrotask(() => wispConn.onClose?.(false));
        },
        abort: () => wispConn.close(),
      };

      stream.onData = (bytes) => {
        if (wispConn._closed) return;
        wispConn.rxBytes += bytes.byteLength;
        wispConn.onData?.(bytes.slice());
      };
      stream.onClose = (reason) => {
        if (wispConn._closed) return;
        wispConn._closed = true;
        wispConn.state = TCP_STATE_CLOSED;
        this.tcpConnsById.delete(id);
        wispRef.hostTcpConns.delete(wispConn);
        wispConn.onClose?.(reason !== 0x02);
      };

      this.tcpConnsById.set(id, wispConn);
      wispRef.hostTcpConns.add(wispConn);
      queueMicrotask(() => {
        if (!wispConn._closed) wispConn.onConnect?.(true);
      });
      return id;
    }

    if (!parsedIp) return -1;

    // Direct loopback into a local virtual TCP listener on 10.0.2.1 / 127.0.0.1
    if (ipStr === this.gatewayIpStr || ipStr === '127.0.0.1') {
      const listener = this.tcpListenersByPort.get(port);
      const clientId = this._nextConnId++;
      if (!listener) {
        queueMicrotask(() => {
          callbacks.onConnect?.(false);
          callbacks.onClose?.(true);
        });
        return clientId;
      }
      const serverId = this._nextConnId++;
      const clientPort = this._allocEphemeralPort();
      const clientConn = new LoopbackTCPConnection(clientId, clientPort, this.gatewayIpStr, port, (c) => {
        this.tcpConnsById.delete(c.id);
      });
      const serverConn = new LoopbackTCPConnection(serverId, port, this.gatewayIpStr, clientPort, (c) => {
        this.tcpConnsById.delete(c.id);
      });
      clientConn.peer = serverConn;
      serverConn.peer = clientConn;
      clientConn.onConnect = callbacks.onConnect ?? null;
      clientConn.onData = callbacks.onData ?? null;
      clientConn.onClose = callbacks.onClose ?? null;
      this.tcpConnsById.set(clientId, clientConn);
      this.tcpConnsById.set(serverId, serverConn);
      this.stats.tcpOutbound++;
      this.stats.tcpAccepted++;

      queueMicrotask(() => {
        listener.onAccept(serverConn);
        clientConn.onConnect?.(true);
      });
      return clientId;
    }

    const remoteIp = parseIpv4(ipStr);
    if (!remoteIp) return -1;

    const localPort = this._allocEphemeralPort();
    const id = this._nextConnId++;
    const tuple = `${ipStr}:${port}->${this.gatewayIpStr}:${localPort}`;
    const conn = new VirtualTCPConnection({
      id,
      tuple,
      localIp: this.gatewayIp,
      localPort,
      remoteIp,
      remotePort: port,
      mtu: this.mtu,
      emitIpv4: (rawIpPkt) => this._transmitIpv4(rawIpPkt, remoteIp),
      onRelease: (c) => {
        this.tcpConnsById.delete(c.id);
        this.tcpConnsByTuple.delete(c.tuple);
      },
    });
    conn.onConnect = callbacks.onConnect ?? null;
    conn.onData = callbacks.onData ?? null;
    conn.onClose = callbacks.onClose ?? null;

    this.tcpConnsById.set(id, conn);
    this.tcpConnsByTuple.set(tuple, conn);
    this.stats.tcpOutbound++;
    conn.connect();
    return id;
  }

  /**
   * Sends bytes over an active virtual TCP connection.
   * @param {number} connId
   * @param {Uint8Array} data
   */
  sendTcp(connId, data) {
    const conn = this.tcpConnsById.get(connId);
    if (!conn) return false;
    conn.write(data);
    return true;
  }

  /**
   * Gracefully closes an active virtual TCP connection.
   * @param {number} connId
   */
  closeTcp(connId) {
    const conn = this.tcpConnsById.get(connId);
    if (!conn) return false;
    conn.close();
    return true;
  }

  /**
   * Opens a virtual UDP socket bound on `10.0.2.1:<port>` (port 0 = ephemeral)
   * with optional IPv4 multicast group memberships (e.g. `224.0.1.22`, `239.255.255.253`,
   * `224.0.0.251`).
   *
   * @param {object} opts
   * @param {number} [opts.port=0]
   * @param {string[]} [opts.multicastGroups=[]]
   * @param {(info: { srcIp: string, srcPort: number, dstIp: string, dstPort: number, data: Uint8Array }) => void} opts.onDatagram
   * @returns {number} sockId
   */
  openUdp({ port = 0, multicastGroups = [], onDatagram }) {
    const boundPort = port > 0 ? (port & 0xffff) : this._allocEphemeralPort();
    const id = this._nextUdpId++;
    this.udpSockets.set(id, {
      id,
      port: boundPort,
      multicastGroups: new Set(multicastGroups.map((g) => g.trim()).filter(Boolean)),
      onDatagram,
    });
    return id;
  }

  /**
   * Sends a UDP datagram from a virtual UDP socket to `dstHost:dstPort`.
   * Delivers onto Ethernet (unicast/broadcast/multicast), MacIP hosts, and
   * local UDP sockets listening on the matching port/multicast group.
   *
   * @param {number} sockId
   * @param {string} dstHost
   * @param {number} dstPort
   * @param {Uint8Array} data
   */
  sendUdp(sockId, dstHost, dstPort, data) {
    const sock = this.udpSockets.get(sockId);
    if (!sock) return false;
    const port = Number(dstPort) | 0;
    if (port <= 0 || port > 65535) return false;

    let ipStr = dstHost.trim();
    if (!ipStr) return false;

    // Refuse private/local/loopback/link-local/ULA/.local targets outside `10.0.2.0/24`.
    if (getPrivateTargetRejectionMessage(ipStr)) {
      this.stats.wispPrivateBlocked++;
      return false;
    }

    let dstIp = parseIpv4(ipStr);
    if (!dstIp) {
      const resolved = this.dns.resolve(ipStr);
      if (resolved) {
        ipStr = resolved;
        dstIp = parseIpv4(ipStr);
      }
    }

    // Off-LAN host UDP datagram -> route via Wisp UDP conntrack when enabled
    if ((!dstIp || this._isForwardableOffLan(dstIp)) && this.wisp) {
      const payload = data instanceof Uint8Array ? data : new Uint8Array(data);
      this.stats.udpTx++;
      this.wisp.udpConntrack.handle({
        srcIp: this.gatewayIpStr,
        srcPort: sock.port,
        dstIp: dstIp ? formatIpv4(dstIp) : ipStr,
        dstIpStr: dstIp ? formatIpv4(dstIp) : ipStr,
        dstPort: port,
        hostSockId: sock.id,
        data: payload,
      });
      return true;
    }

    if (!dstIp) return false;

    const payload = data instanceof Uint8Array ? data : new Uint8Array(data);
    this.stats.udpTx++;

    // Handle local DNS queries sent via virtual UDP socket to 10.0.2.1:53
    if ((ipStr === this.gatewayIpStr || ipStr === '127.0.0.1') && port === DNS_PORT) {
      this.stats.dnsQueries++;
      const reply = this.dns.handleQuery(payload);
      if (reply) {
        queueMicrotask(() => {
          sock.onDatagram?.({
            srcIp: this.gatewayIpStr,
            srcPort: DNS_PORT,
            dstIp: this.gatewayIpStr,
            dstPort: sock.port,
            data: reply,
          });
        });
      }
      return true;
    }

    // Deliver locally to any other virtual UDP socket bound to `port` (unicast to
    // 10.0.2.1/127.0.0.1, broadcast, or joined multicast group).
    const isLocal = ipStr === this.gatewayIpStr || ipStr === '127.0.0.1';
    const isMcast = isMulticastIp(dstIp);
    const isBcast = isBroadcastIp(dstIp, this.broadcastIp);
    if (isLocal || isMcast || isBcast) {
      for (const other of this.udpSockets.values()) {
        if (other.id === sock.id) continue;
        if (other.port !== port) continue;
        if (isMcast && !other.multicastGroups.has(ipStr)) continue;
        const copy = payload.slice();
        queueMicrotask(() => {
          other.onDatagram?.({
            srcIp: this.gatewayIpStr,
            srcPort: sock.port,
            dstIp: ipStr,
            dstPort: port,
            data: copy,
          });
        });
      }
      if (isLocal) return true;
    }

    const rawIpPkt = encodeIpv4Packet({
      ipv4: { proto: IPV4_PROTO_UDP, src: this.gatewayIp, dest: dstIp },
      udp: { sport: sock.port, dport: port, data: payload },
    });
    this._transmitIpv4(rawIpPkt, dstIp);
    return true;
  }

  /**
   * Closes a virtual UDP socket.
   * @param {number} sockId
   */
  closeUdp(sockId) {
    return this.udpSockets.delete(sockId);
  }

  // -------------------------------------------------------------------------
  // MacIP Gateway Raw IPv4 Hooks (DDP type 22 <-> Virtual LAN 10.0.2.x)
  // -------------------------------------------------------------------------

  /**
   * Registers a MacIP-assigned IPv4 address (e.g. `10.0.2.201`) so the router
   * proxy-ARPs for it on Ethernet and forwards return IPv4 packets back to
   * `onPacket(rawIpv4Packet)` for DDP type 22 encapsulation.
   *
   * @param {string} ipStr
   * @param {(rawIpPacket: Uint8Array) => void} onPacket
   */
  registerMacIPHost(ipStr, onPacket) {
    const ip = parseIpv4(ipStr);
    if (!ip || typeof onPacket !== 'function') return false;
    this.macipHosts.set(formatIpv4(ip), onPacket);
    return true;
  }

  /**
   * Unregisters a MacIP host IPv4 address.
   * @param {string} ipStr
   */
  unregisterMacIPHost(ipStr) {
    return this.macipHosts.delete(ipStr.trim());
  }

  /**
   * Injects one raw IPv4 packet received from a Classic Mac over MacIP
   * (DDP protocol type 22) into the virtual router.
   * @param {Uint8Array} rawIpPacket
   */
  injectRawIPv4(rawIpPacket) {
    const parsed = parseIpv4Packet(rawIpPacket);
    if (!parsed || !parsed.ipv4) return false;
    this.stats.macipRx++;
    this._handleIpv4Packet(parsed, null);
    return true;
  }

  // -------------------------------------------------------------------------
  // L2 Ethernet Ingress
  // -------------------------------------------------------------------------

  /**
   * Processes one raw Ethernet II frame arriving from `L2EthernetSwitch`.
   * Ignores IEEE 802.3 EtherTalk frames (type <= 1500) with zero overhead.
   * @param {Uint8Array} frame
   */
  handleEthernetFrame(frame) {
    if (!(frame instanceof Uint8Array) || frame.byteLength < 14) return;
    const ethertype = (frame[12] << 8) | frame[13];
    if (ethertype !== ETHERTYPE_ARP && ethertype !== ETHERTYPE_IPV4) return;

    this.stats.ethRx++;
    const parsed = parseEthernet(frame);
    if (!parsed) return;

    if (parsed.arp) {
      this._handleArp(parsed);
    } else if (parsed.ipv4) {
      // Learn sender's IPv4 -> MAC mapping from non-zero source IP
      const srcIpStr = formatIpv4(parsed.ipv4.src);
      if (srcIpStr !== '0.0.0.0' && (parsed.eth.src[0] & 0x01) === 0) {
        this._learnArp(srcIpStr, parsed.eth.src);
      }
      this._handleIpv4Packet(parsed, parsed.eth.src);
    }
  }

  // -------------------------------------------------------------------------
  // ARP & IPv4 Dispatch
  // -------------------------------------------------------------------------

  _handleArp(parsed) {
    const arp = parsed.arp;
    if (arp.htype !== 1 || arp.ptype !== ETHERTYPE_IPV4) return;

    const spaStr = formatIpv4(arp.spa);
    if (spaStr !== '0.0.0.0' && (arp.sha[0] & 0x01) === 0) {
      this._learnArp(spaStr, arp.sha);
    }

    if (arp.oper === ARP_OP_REQUEST) {
      this.stats.arpRequests++;
      const tpaStr = formatIpv4(arp.tpa);
      // Answer ARP for our gateway IP (10.0.2.1) AND proxy-ARP for MacIP hosts
      if (tpaStr === this.gatewayIpStr || this.macipHosts.has(tpaStr)) {
        const reply = encodeEthernetFrame({
          eth: { dest: arp.sha, src: this.gatewayMac, ethertype: ETHERTYPE_ARP },
          arp: {
            oper: ARP_OP_REPLY,
            sha: this.gatewayMac,
            spa: arp.tpa,
            tha: arp.sha,
            tpa: arp.spa,
          },
        });
        this.stats.arpReplies++;
        this.onSendEthernet?.(reply);
      }
    }
  }

  _learnArp(ipStr, macBytes) {
    const mac = macBytes.slice();
    this.arpTable.set(ipStr, { mac, lastSeen: Date.now() });

    const queued = this.pendingArpQueue.get(ipStr);
    if (queued && queued.length > 0) {
      this.pendingArpQueue.delete(ipStr);
      for (const item of queued) {
        const frame = wrapEthernet(
          { dest: mac, src: this.gatewayMac, ethertype: ETHERTYPE_IPV4 },
          item.pkt,
        );
        this.onSendEthernet?.(frame);
      }
    }
  }

  _handleIpv4Packet(parsed, srcMac) {
    const ip = parsed.ipv4;
    const dstStr = formatIpv4(ip.dest);

    // 1. Packet destined to a registered MacIP host -> forward raw IPv4 directly
    if (this.macipHosts.has(dstStr)) {
      const deliver = this.macipHosts.get(dstStr);
      if (deliver) {
        this.stats.macipTx++;
        deliver(ip.raw.slice());
      }
      return;
    }

    const isForGateway = ipEquals(ip.dest, this.gatewayIp);
    const isBcast = isBroadcastIp(ip.dest, this.broadcastIp);
    const isMcast = isMulticastIp(ip.dest);

    // 2. Off-LAN unicast TCP/UDP from Ethernet or MacIP guests -> Wisp uplink when enabled
    if (!isForGateway && !isBcast && !isMcast && !this._isOnLan(ip.dest)) {
      if (this._isForwardableOffLan(ip.dest)) {
        if (this.wisp) {
          if (parsed.tcp) {
            this._handleWispGuestTcp(parsed, srcMac);
          } else if (parsed.udp) {
            this.wisp.udpConntrack.handle({
              srcIp: ip.src.slice(),
              srcPort: parsed.udp.sport,
              dstIp: ip.dest.slice(),
              dstPort: parsed.udp.dport,
              srcMac: srcMac ? srcMac.slice() : null,
              data: parsed.udp.data.slice(),
            });
          }
        }
      } else {
        // Private / loopback / link-local / CGNAT IP outside 10.0.2.0/24: never forward
        // to a public Wisp relay; reply with TCP RST so Classic Mac guests fail fast.
        if (this.wisp) {
          this.stats.wispPrivateBlocked++;
        }
        if (parsed.tcp && !parsed.tcp.rst) {
          const rstPkt = encodeIpv4Packet({
            ipv4: { proto: IPV4_PROTO_TCP, src: ip.dest, dest: ip.src },
            tcp: {
              sport: parsed.tcp.dport,
              dport: parsed.tcp.sport,
              seq: parsed.tcp.ack ? parsed.tcp.ackn : 0,
              ackn: (parsed.tcp.seq + (parsed.tcp.syn || parsed.tcp.fin ? 1 : 0) + (parsed.tcpData?.byteLength || 0)) >>> 0,
              winsize: 0,
              rst: true,
              ack: !parsed.tcp.ack,
            },
          });
          this._transmitIpv4(rstPkt, ip.src, srcMac);
        }
      }
      return;
    }

    // 2b. Packet from a MacIP host destined to an on-LAN Ethernet guest (10.0.2.0/24)
    if (!srcMac && !isForGateway && !isBcast && !isMcast) {
      this._transmitIpv4(ip.raw.slice(), ip.dest);
      return;
    }

    // 3. ICMP Echo Request to 10.0.2.1 -> reply immediately
    if (parsed.icmp && isForGateway && parsed.icmp.type === ICMP_ECHO_REQUEST) {
      const replyPkt = encodeIpv4Packet({
        ipv4: { proto: IPV4_PROTO_ICMP, src: this.gatewayIp, dest: ip.src },
        icmp: { type: ICMP_ECHO_REPLY, code: 0, data: parsed.icmp.data },
      });
      this.stats.icmpEchoReplies++;
      this._transmitIpv4(replyPkt, ip.src, srcMac);
      return;
    }

    // 4. UDP (DHCP :67, DNS :53, and registered virtual UDP sockets / multicast)
    if (parsed.udp) {
      this._handleUdp(parsed, srcMac, isForGateway, isBcast, isMcast);
      return;
    }

    // 5. TCP destined to 10.0.2.1
    if (parsed.tcp && isForGateway) {
      this._handleTcp(parsed, srcMac);
    }
  }

  /**
   * Asks the name server on the internet through the relay. Over TCP if the relay carries no UDP, which
   * either its preset says or an unanswered UDP query shows.
   *
   * @param {Uint8Array} query
   * @param {(reply: Uint8Array|null) => void} done - Called once, with null if there is no answer
   */
  _lookUpUpstream(query, done) {
    const wisp = this.wisp;
    const overTcp = (next) => this._queryUpstream(wisp, 'tcp', query, next);
    if (wisp.dnsOverTcp) {
      overTcp(done);
      return;
    }
    this._queryUpstream(wisp, 'udp', query, (reply) => {
      // Without a connection, or when the uplink was turned off in the meantime, TCP can't help either.
      if (reply || this.wisp !== wisp || !wisp.client.connected) {
        done(reply);
        return;
      }
      overTcp((tcpReply) => {
        if (tcpReply) wisp.dnsOverTcp = true;
        done(tcpReply);
      });
    });
  }

  /** One query over one stream. Gives up after three seconds. */
  _queryUpstream(wisp, transport, query, done) {
    const stream = wisp.client.open(transport, wisp.dnsUpstream, DNS_PORT);
    let isDone = false;
    const finish = (reply) => {
      if (isDone) return;
      isDone = true;
      clearTimeout(timer);
      stream.close();
      done(reply);
    };
    const timer = setTimeout(() => finish(null), 3000);
    stream.onClose = () => finish(null);
    if (transport === 'udp') {
      stream.onData = (data) => finish(data.slice());
      stream.send(query);
      return;
    }
    // Over TCP the length comes first, in two bytes, and a message can arrive in parts (RFC 7766, section 8).
    let received = new Uint8Array(0);
    stream.onData = (data) => {
      const joined = new Uint8Array(received.byteLength + data.byteLength);
      joined.set(received);
      joined.set(data, received.byteLength);
      received = joined;
      if (received.byteLength < 2) return;
      const length = (received[0] << 8) | received[1];
      if (received.byteLength >= 2 + length) finish(received.slice(2, 2 + length));
    };
    const message = new Uint8Array(2 + query.byteLength);
    message[0] = query.byteLength >> 8;
    message[1] = query.byteLength & 0xff;
    message.set(query, 2);
    stream.send(message);
  }

  _handleUdp(parsed, srcMac, isForGateway, isBcast, isMcast) {
    const ip = parsed.ipv4;
    const udp = parsed.udp;
    const dstStr = formatIpv4(ip.dest);
    const srcStr = formatIpv4(ip.src);

    // DHCPv4 Server (UDP :67)
    if (udp.dport === DHCP_SERVER_PORT && (isBcast || isForGateway)) {
      this.stats.dhcpMessages++;
      const res = this.dhcp.handleMessage(udp.data);
      if (res) {
        const destIp = res.broadcast ? parseIpv4('255.255.255.255') : res.yiaddr;
        const destMac = res.broadcast ? MAC_BROADCAST : (srcMac || res.chaddr);
        const replyFrame = encodeEthernetFrame({
          eth: { dest: destMac, src: this.gatewayMac, ethertype: ETHERTYPE_IPV4 },
          ipv4: { proto: IPV4_PROTO_UDP, src: this.gatewayIp, dest: destIp },
          udp: { sport: DHCP_SERVER_PORT, dport: DHCP_CLIENT_PORT, data: res.payload },
        });
        this.onSendEthernet?.(replyFrame);
      }
      return;
    }

    // Local DNS Server (UDP :53) with optional Wisp upstream forwarding for unknown domains
    if (udp.dport === DNS_PORT && isForGateway) {
      this.stats.dnsQueries++;
      const replyPayload = this.dns.handleQuery(udp.data);
      if (replyPayload) {
        const rcode = replyPayload[3] & 0x0f;
        // Forward NXDOMAIN external lookups over Wisp UDP :53 when Wisp uplink is enabled
        if (rcode === 3 && this.wisp) {
          this.stats.dnsForwarded++;
          const guestIp = ip.src.slice();
          const guestPort = udp.sport;
          const guestMac = srcMac ? srcMac.slice() : null;
          this._lookUpUpstream(udp.data.slice(), (upstreamReply) => {
            const replyPkt = encodeIpv4Packet({
              ipv4: { proto: IPV4_PROTO_UDP, src: this.gatewayIp, dest: guestIp },
              udp: { sport: DNS_PORT, dport: guestPort, data: upstreamReply ?? replyPayload },
            });
            this._transmitIpv4(replyPkt, guestIp, guestMac);
          });
          return;
        }
        const replyPkt = encodeIpv4Packet({
          ipv4: { proto: IPV4_PROTO_UDP, src: this.gatewayIp, dest: ip.src },
          udp: { sport: DNS_PORT, dport: udp.sport, data: replyPayload },
        });
        this._transmitIpv4(replyPkt, ip.src, srcMac);
      }
      return;
    }

    // Dispatch to matching virtual UDP sockets (unicast to 10.0.2.1, broadcast, or multicast)
    if (isForGateway || isBcast || isMcast) {
      for (const sock of this.udpSockets.values()) {
        if (sock.port !== udp.dport) continue;
        if (isMcast && !sock.multicastGroups.has(dstStr)) continue;
        this.stats.udpRx++;
        sock.onDatagram?.({
          srcIp: srcStr,
          srcPort: udp.sport,
          dstIp: dstStr,
          dstPort: udp.dport,
          data: udp.data.slice(),
        });
      }
    }
  }

  /**
   * Terminates an off-LAN guest TCP connection (from an Ethernet or MacIP guest)
   * and bridges it over a multiplexed Wisp TCP stream to `dstIp:dstPort`.
   */
  _handleWispGuestTcp(parsed, srcMac) {
    const ip = parsed.ipv4;
    const tcp = parsed.tcp;
    const srcStr = formatIpv4(ip.src);
    const dstStr = formatIpv4(ip.dest);
    const tuple = `${srcStr}:${tcp.sport}->${dstStr}:${tcp.dport}`;

    const existing = this.tcpConnsByTuple.get(tuple);
    if (existing) {
      if (tcp.syn && !tcp.ack && !existing.isRepeatedSyn(tcp)) {
        existing.abort();
      } else {
        existing.process(tcp, parsed.tcpData);
        return;
      }
    }

    if (tcp.syn && !tcp.ack && this.wisp) {
      const wispRef = this.wisp;
      const id = this._nextConnId++;
      const remoteIp = ip.src.slice();
      const targetIp = ip.dest.slice();
      const pinnedMac = srcMac ? srcMac.slice() : null;
      const stream = wispRef.client.open('tcp', dstStr, tcp.dport);
      this.stats.wispTcpStreams++;

      const conn = new VirtualTCPConnection({
        id,
        tuple,
        localIp: targetIp,
        localPort: tcp.dport,
        remoteIp,
        remotePort: tcp.sport,
        mtu: this.mtu,
        emitIpv4: (rawIpPkt) => this._transmitIpv4(rawIpPkt, remoteIp, pinnedMac),
        onRelease: (c) => {
          this.tcpConnsById.delete(c.id);
          this.tcpConnsByTuple.delete(c.tuple);
          wispRef.guestTcpFlows.delete(c);
        },
      });

      conn.onData = (bytes) => stream.send(bytes);
      // Wisp can't close one direction only. A guest that ends its side may still expect a reply, and a
      // server may wait for the end of the data before it answers. So everything is sent first, and the
      // stream is closed once the server has been silent for a moment.
      let halfCloseTimer = null;
      const armHalfClose = () => {
        clearTimeout(halfCloseTimer);
        halfCloseTimer = setTimeout(() => {
          stream.close();
          conn.close();
        }, this.halfCloseGraceMs);
      };
      conn.onEnd = () => stream.whenSent(armHalfClose);
      conn.onClose = () => {
        clearTimeout(halfCloseTimer);
        stream.close();
      };
      stream.onData = (bytes) => {
        if (halfCloseTimer !== null) armHalfClose();
        conn.write(bytes);
      };
      stream.onClose = () => {
        clearTimeout(halfCloseTimer);
        conn.close();
      };

      this.tcpConnsById.set(id, conn);
      this.tcpConnsByTuple.set(tuple, conn);
      wispRef.guestTcpFlows.add(conn);
      conn.accept(tcp);
      return;
    }

    if (!tcp.rst) {
      const rstPkt = encodeIpv4Packet({
        ipv4: { proto: IPV4_PROTO_TCP, src: ip.dest, dest: ip.src },
        tcp: {
          sport: tcp.dport,
          dport: tcp.sport,
          seq: tcp.ack ? tcp.ackn : 0,
          ackn: (tcp.seq + (tcp.syn || tcp.fin ? 1 : 0) + (parsed.tcpData?.byteLength || 0)) >>> 0,
          winsize: 0,
          rst: true,
          ack: !tcp.ack,
        },
      });
      this._transmitIpv4(rstPkt, ip.src, srcMac);
    }
  }

  _handleTcp(parsed, srcMac) {
    const ip = parsed.ipv4;
    const tcp = parsed.tcp;
    const srcStr = formatIpv4(ip.src);
    const tuple = `${srcStr}:${tcp.sport}->${this.gatewayIpStr}:${tcp.dport}`;

    // Existing connection?
    const existing = this.tcpConnsByTuple.get(tuple);
    if (existing) {
      if (tcp.syn && !tcp.ack && !existing.isRepeatedSyn(tcp)) {
        // A SYN with another sequence number replaces the stale connection on the same 4-tuple
        existing.abort();
      } else {
        existing.process(tcp, parsed.tcpData);
        return;
      }
    }

    // Inbound SYN to a listening port on 10.0.2.1
    if (tcp.syn && !tcp.ack) {
      const listener = this.tcpListenersByPort.get(tcp.dport);
      if (listener) {
        const id = this._nextConnId++;
        const remoteIp = ip.src.slice();
        const pinnedMac = srcMac ? srcMac.slice() : null;
        const conn = new VirtualTCPConnection({
          id,
          tuple,
          localIp: this.gatewayIp,
          localPort: tcp.dport,
          remoteIp,
          remotePort: tcp.sport,
          mtu: this.mtu,
          emitIpv4: (rawIpPkt) => this._transmitIpv4(rawIpPkt, remoteIp, pinnedMac),
          onRelease: (c) => {
            this.tcpConnsById.delete(c.id);
            this.tcpConnsByTuple.delete(c.tuple);
          },
        });
        this.tcpConnsById.set(id, conn);
        this.tcpConnsByTuple.set(tuple, conn);
        this.stats.tcpAccepted++;
        conn.accept(tcp);
        listener.onAccept(conn);
        return;
      }
    }

    // No listener / unknown tuple -> send RFC 793 RST
    if (!tcp.rst) {
      const rstPkt = encodeIpv4Packet({
        ipv4: { proto: IPV4_PROTO_TCP, src: this.gatewayIp, dest: ip.src },
        tcp: {
          sport: tcp.dport,
          dport: tcp.sport,
          seq: tcp.ack ? tcp.ackn : 0,
          ackn: (tcp.seq + (tcp.syn || tcp.fin ? 1 : 0) + (parsed.tcpData?.byteLength || 0)) >>> 0,
          winsize: 0,
          rst: true,
          ack: !tcp.ack,
        },
      });
      this._transmitIpv4(rstPkt, ip.src, srcMac);
    }
  }

  /**
   * Routes a serialized IPv4 packet either back to a registered MacIP host
   * (DDP type 22) or out onto `L2EthernetSwitch` (resolving ARP if needed).
   * @param {Uint8Array} rawIpPacket
   * @param {Uint8Array} dstIp
   * @param {Uint8Array|null} [knownMac=null]
   */
  _transmitIpv4(rawIpPacket, dstIp, knownMac = null) {
    const dstStr = formatIpv4(dstIp);

    // 1. Registered MacIP host takes precedence over Ethernet
    const macipDeliver = this.macipHosts.get(dstStr);
    if (macipDeliver) {
      this.stats.macipTx++;
      macipDeliver(rawIpPacket);
      return;
    }

    // 2. Ethernet broadcast / multicast destination MAC
    if (isBroadcastIp(dstIp, this.broadcastIp)) {
      this.onSendEthernet?.(
        wrapEthernet({ dest: MAC_BROADCAST, src: this.gatewayMac, ethertype: ETHERTYPE_IPV4 }, rawIpPacket),
      );
      return;
    }
    if (isMulticastIp(dstIp)) {
      this.onSendEthernet?.(
        wrapEthernet({ dest: multicastIpToMac(dstIp), src: this.gatewayMac, ethertype: ETHERTYPE_IPV4 }, rawIpPacket),
      );
      return;
    }

    // 3. Known MAC or cached ARP entry
    const targetMac = knownMac || this.arpTable.get(dstStr)?.mac || null;
    if (targetMac) {
      this.onSendEthernet?.(
        wrapEthernet({ dest: targetMac, src: this.gatewayMac, ethertype: ETHERTYPE_IPV4 }, rawIpPacket),
      );
      return;
    }

    // 4. Queue packet and emit ARP Who-Has on the virtual Ethernet LAN
    let queue = this.pendingArpQueue.get(dstStr);
    if (!queue) {
      queue = [];
      this.pendingArpQueue.set(dstStr, queue);
    }
    if (queue.length < 16) {
      queue.push({ pkt: rawIpPacket, queuedAt: Date.now() });
    }
    const arpReq = encodeEthernetFrame({
      eth: { dest: MAC_BROADCAST, src: this.gatewayMac, ethertype: ETHERTYPE_ARP },
      arp: {
        oper: ARP_OP_REQUEST,
        sha: this.gatewayMac,
        spa: this.gatewayIp,
        tha: MAC_ZERO,
        tpa: dstIp,
      },
    });
    this.onSendEthernet?.(arpReq);
  }

  _allocEphemeralPort() {
    const p = this._nextEphemeralPort++;
    if (this._nextEphemeralPort > 65000) this._nextEphemeralPort = 49152;
    return p;
  }

  /**
   * Returns a JSON-safe telemetry snapshot of the virtual TCP/IP router.
   */
  snapshot() {
    const arp = {};
    for (const [ip, entry] of this.arpTable.entries()) {
      arp[ip] = formatMac(entry.mac);
    }
    return {
      gatewayIp: this.gatewayIpStr,
      gatewayMac: this.gatewayMacStr,
      subnetMask: this.subnetMaskStr,
      dhcpLeases: this.dhcp.getLeases(),
      arpTable: arp,
      macipHosts: Array.from(this.macipHosts.keys()),
      tcpListeners: Array.from(this.tcpListenersById.values()).map((l) => ({
        id: l.id,
        port: l.port,
      })),
      tcpConnections: Array.from(this.tcpConnsById.values()).map((c) => ({
        id: c.id,
        localPort: c.localPort,
        remoteIp: c.remoteIpStr,
        remotePort: c.remotePort,
        state: c.state,
        txBytes: c.txBytes,
        rxBytes: c.rxBytes,
      })),
      udpSockets: Array.from(this.udpSockets.values()).map((s) => ({
        id: s.id,
        port: s.port,
        multicastGroups: Array.from(s.multicastGroups),
      })),
      wisp: this.wispStatus(),
      stats: { ...this.stats },
    };
  }
}
