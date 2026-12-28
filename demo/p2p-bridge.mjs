// p2p-bridge.mjs
// Browser-to-browser L2 / EtherTalk Phase 2 peering fabric for AfterTalk's
// `/demo/` browser virtual AppleTalk LAN, inspired by Yore's `YoreNet`
// (`sdk/system/yorenet/internal/fabric.ts`: STUN/TURN fallback, TX/RX counters,
// peer tracking, and zero-server data plane).
//
// Supports two interoperable peering modes on the shared `L2EthernetSwitch`:
// 1. Same-browser multi-tab peering via `BroadcastChannel` (100% offline,
//    zero-server — open `/demo/` in two tabs and they auto-peer immediately!).
// 2. Cross-browser / Internet peering via WebRTC `RTCPeerConnection` +
//    `RTCDataChannel` using compact copy/paste SDP Offer/Answer codes
//    (`aftertalk-offer:<base64url>` / `aftertalk-answer:<base64url>`) with
//    STUN + YoreNet's public Metered OpenRelay TURN fallback.
//
// Loop prevention:
// Each remote peer attaches to `L2EthernetSwitch` as its own switch port
// (`p2p:<peerId>`). When a frame arrives from a remote peer, it is injected
// on `p2p:<peerId>`, so the switch forwards it to local ports (AfterTalk +
// local Classic Macs) and never echoes it back to `p2p:<peerId>`. In addition,
// we only bridge frames originating from *local* ports out to P2P peers (split-
// horizon L2 forwarding) so multi-peer meshes never create broadcast storms.

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

/**
 * Public STUN + YoreNet open-relay TURN configuration for NAT traversal when
 * direct ICE candidates cannot punch through symmetric NATs.
 * Attribution: TURN server list from Yore (`sdk/system/yorenet/internal/fabric.ts`).
 */
export const DEFAULT_ICE_SERVERS = [
  { urls: ['stun:stun.l.google.com:19302', 'stun:stun1.l.google.com:19302'] },
  {
    urls: 'turn:openrelay.metered.ca:80',
    username: 'openrelayproject',
    credential: 'openrelayproject',
  },
  {
    urls: 'turn:openrelay.metered.ca:80?transport=tcp',
    username: 'openrelayproject',
    credential: 'openrelayproject',
  },
  {
    urls: 'turn:openrelay.metered.ca:443?transport=tcp',
    username: 'openrelayproject',
    credential: 'openrelayproject',
  },
];

export const OFFER_PREFIX = 'aftertalk-offer:';
export const ANSWER_PREFIX = 'aftertalk-answer:';

function toBase64Url(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.byteLength; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function fromBase64Url(str) {
  const padded = str.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((str.length + 3) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function encodeSignalCode(prefix, payload) {
  const json = JSON.stringify(payload);
  return prefix + toBase64Url(textEncoder.encode(json));
}

export function decodeSignalCode(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  let kind = null;
  let body = null;
  if (trimmed.startsWith(OFFER_PREFIX)) {
    kind = 'offer';
    body = trimmed.slice(OFFER_PREFIX.length);
  } else if (trimmed.startsWith(ANSWER_PREFIX)) {
    kind = 'answer';
    body = trimmed.slice(ANSWER_PREFIX.length);
  } else {
    return null;
  }
  try {
    const parsed = JSON.parse(textDecoder.decode(fromBase64Url(body)));
    if (!parsed || typeof parsed.sdp !== 'string' || typeof parsed.peerId !== 'string') {
      return null;
    }
    return { kind, ...parsed };
  } catch {
    return null;
  }
}

function generatePeerId() {
  const bytes = new Uint8Array(8);
  if (typeof crypto !== 'undefined' && crypto.getRandomValues) {
    crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < bytes.length; i++) bytes[i] = Math.floor(Math.random() * 256);
  }
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

/**
 * Browser P2P L2 Ethernet bridge connecting `L2EthernetSwitch` across tabs
 * (`BroadcastChannel`) and across browsers/internet (`RTCPeerConnection`).
 */
export class BrowserP2PBridge {
  /**
   * @param {object} opts
   * @param {import('./l2-switch.mjs').L2EthernetSwitch} opts.ethSwitch
   * @param {string} [opts.peerId]
   * @param {string} [opts.displayName='AfterTalk Browser']
   * @param {string} [opts.zoneName='AfterTalk']
   * @param {string} [opts.roomName='aftertalk-lan']
   * @param {((event: object) => void)|null} [opts.onEvent=null]
   * @param {typeof BroadcastChannel} [opts.BroadcastChannelImpl]
   * @param {typeof RTCPeerConnection} [opts.RTCPeerConnectionImpl]
   * @param {Array<object>} [opts.iceServers]
   */
  constructor(opts) {
    this.ethSwitch = opts.ethSwitch;
    this.peerId = opts.peerId || generatePeerId();
    this.displayName = opts.displayName || 'AfterTalk Browser';
    this.zoneName = opts.zoneName || 'AfterTalk';
    this.roomName = opts.roomName || 'aftertalk-lan';
    this.onEvent = opts.onEvent ?? null;
    this._BroadcastChannel = opts.BroadcastChannelImpl ?? globalThis.BroadcastChannel ?? null;
    this._RTCPeerConnection = opts.RTCPeerConnectionImpl ?? globalThis.RTCPeerConnection ?? null;
    this.iceServers = opts.iceServers ?? DEFAULT_ICE_SERVERS;

    this.running = false;
    this._channel = null;
    this._heartbeatTimer = null;
    this._pruneTimer = null;

    /** @type {Map<string, object>} peerId -> peer record */
    this.peers = new Map();
    /** @type {Map<string, { pc: RTCPeerConnection, dc: RTCDataChannel|null, peerId: string|null, createdAt: number }>} */
    this._pendingWebRTC = new Map();

    this.stats = {
      txFrames: 0,
      rxFrames: 0,
      txBytes: 0,
      rxBytes: 0,
    };

    this._lastOfferCode = '';
    this._lastAnswerCode = '';
  }

  /**
   * Starts P2P peering on `BroadcastChannel` (same-browser multi-tab discovery
   * and frame bridging) and readies WebRTC SDP peering.
   * @param {{ displayName?: string, zoneName?: string, roomName?: string }} [cfg]
   */
  start(cfg = {}) {
    if (cfg.displayName) this.displayName = cfg.displayName;
    if (cfg.zoneName) this.zoneName = cfg.zoneName;
    if (cfg.roomName) this.roomName = cfg.roomName;

    if (this.running) {
      this._broadcastHello(true);
      this._emitEvent({ type: 'state', snapshot: this.snapshot() });
      return true;
    }
    this.running = true;

    if (this._BroadcastChannel) {
      const channelName = `aftertalk-demo-p2p-v1:${this.roomName}`;
      this._channel = new this._BroadcastChannel(channelName);
      this._channel.onmessage = (ev) => this._handleBroadcastMessage(ev?.data);
      this._broadcastHello(true);
      this._heartbeatTimer = setInterval(() => this._broadcastHello(false), 3000);
      this._pruneTimer = setInterval(() => this._pruneStaleTabPeers(), 5000);
    }

    this._emitEvent({ type: 'started', snapshot: this.snapshot() });
    return true;
  }

  /**
   * Stops P2P peering, closes BroadcastChannel and all WebRTC connections, and
   * detaches all remote peer ports from `L2EthernetSwitch`.
   */
  stop() {
    if (!this.running) return;
    this.running = false;

    if (this._heartbeatTimer) {
      clearInterval(this._heartbeatTimer);
      this._heartbeatTimer = null;
    }
    if (this._pruneTimer) {
      clearInterval(this._pruneTimer);
      this._pruneTimer = null;
    }

    if (this._channel) {
      try {
        this._channel.postMessage({ type: 'bye', peerId: this.peerId });
      } catch {}
      try {
        this._channel.close();
      } catch {}
      this._channel = null;
    }

    for (const peerId of Array.from(this.peers.keys())) {
      this._removePeer(peerId);
    }
    for (const entry of this._pendingWebRTC.values()) {
      try { entry.dc?.close(); } catch {}
      try { entry.pc?.close(); } catch {}
    }
    this._pendingWebRTC.clear();

    this._emitEvent({ type: 'stopped', snapshot: this.snapshot() });
  }

  // -------------------------------------------------------------------------
  // WebRTC Copy/Paste Offer/Answer Peering (YoreNet-style zero-relay data plane)
  // -------------------------------------------------------------------------

  /**
   * Creates a complete WebRTC SDP offer code (`aftertalk-offer:<base64url>`)
   * with gathered ICE candidates so another browser can connect P2P.
   * @param {number} [iceTimeoutMs=2500]
   * @returns {Promise<string>}
   */
  async createWebRTCOffer(iceTimeoutMs = 2500) {
    if (!this._RTCPeerConnection) {
      throw new Error('WebRTC RTCPeerConnection is unavailable in this environment');
    }
    if (!this.running) this.start();

    const offerId = generatePeerId();
    const pc = new this._RTCPeerConnection({ iceServers: this.iceServers });
    const dc = pc.createDataChannel('aftertalk-l2', { ordered: false, maxRetransmits: 0 });
    dc.binaryType = 'arraybuffer';

    const pending = { id: offerId, pc, dc, remotePeerId: null, createdAt: Date.now() };
    this._pendingWebRTC.set(offerId, pending);

    this._wireDataChannel(pending, dc);

    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    await this._waitForIceGathering(pc, iceTimeoutMs);

    const code = encodeSignalCode(OFFER_PREFIX, {
      offerId,
      peerId: this.peerId,
      displayName: this.displayName,
      zoneName: this.zoneName,
      sdp: pc.localDescription?.sdp || offer.sdp,
    });
    this._lastOfferCode = code;
    this._emitEvent({ type: 'offer_created', code, snapshot: this.snapshot() });
    return code;
  }

  /**
   * Accepts either an incoming WebRTC offer code (`aftertalk-offer:...`, returning
   * an `aftertalk-answer:...` string to send back) OR an answer code
   * (`aftertalk-answer:...`, completing an outbound offer).
   *
   * @param {string} signalCode
   * @param {number} [iceTimeoutMs=2500]
   * @returns {Promise<{ kind: 'answer'|'connected', answerCode?: string, peerId: string }>}
   */
  async acceptWebRTCSignal(signalCode, iceTimeoutMs = 2500) {
    if (!this._RTCPeerConnection) {
      throw new Error('WebRTC RTCPeerConnection is unavailable in this environment');
    }
    const decoded = decodeSignalCode(signalCode);
    if (!decoded) {
      throw new Error('Invalid AfterTalk WebRTC offer/answer code');
    }
    if (!this.running) this.start();

    if (decoded.kind === 'offer') {
      const pc = new this._RTCPeerConnection({ iceServers: this.iceServers });
      const pending = {
        id: decoded.offerId || generatePeerId(),
        pc,
        dc: null,
        remotePeerId: decoded.peerId,
        remoteDisplayName: decoded.displayName || 'Remote Peer',
        remoteZoneName: decoded.zoneName || 'AfterTalk',
        createdAt: Date.now(),
      };
      this._pendingWebRTC.set(pending.id, pending);
      pc.ondatachannel = (ev) => {
        pending.dc = ev.channel;
        pending.dc.binaryType = 'arraybuffer';
        this._wireDataChannel(pending, ev.channel);
      };

      await pc.setRemoteDescription({ type: 'offer', sdp: decoded.sdp });
      const answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      await this._waitForIceGathering(pc, iceTimeoutMs);

      const answerCode = encodeSignalCode(ANSWER_PREFIX, {
        offerId: pending.id,
        peerId: this.peerId,
        displayName: this.displayName,
        zoneName: this.zoneName,
        sdp: pc.localDescription?.sdp || answer.sdp,
      });
      this._lastAnswerCode = answerCode;
      this._emitEvent({ type: 'answer_created', code: answerCode, peerId: decoded.peerId, snapshot: this.snapshot() });
      return { kind: 'answer', answerCode, peerId: decoded.peerId };
    }

    // decoded.kind === 'answer'
    const pending =
      (decoded.offerId && this._pendingWebRTC.get(decoded.offerId)) ||
      Array.from(this._pendingWebRTC.values()).find((p) => p.pc.signalingState === 'have-local-offer');
    if (!pending) {
      throw new Error('No matching pending WebRTC offer found for this answer code');
    }
    pending.remotePeerId = decoded.peerId;
    pending.remoteDisplayName = decoded.displayName || 'Remote Peer';
    pending.remoteZoneName = decoded.zoneName || 'AfterTalk';
    await pending.pc.setRemoteDescription({ type: 'answer', sdp: decoded.sdp });
    this._emitEvent({ type: 'answer_accepted', peerId: decoded.peerId, snapshot: this.snapshot() });
    return { kind: 'connected', peerId: decoded.peerId };
  }

  _wireDataChannel(pending, dc) {
    dc.onopen = () => {
      const remoteId = pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`;
      const peer = this._ensurePeer({
        peerId: remoteId,
        displayName: pending.remoteDisplayName || 'WebRTC Peer',
        zoneName: pending.remoteZoneName || 'AfterTalk',
        transport: 'webrtc',
        sendFrame: (frame) => {
          if (dc.readyState === 'open') {
            dc.send(frame);
          }
        },
        close: () => {
          try { dc.close(); } catch {}
          try { pending.pc.close(); } catch {}
        },
      });
      // Send initial metadata hello over the data channel
      try {
        dc.send(JSON.stringify({
          type: 'hello',
          peerId: this.peerId,
          displayName: this.displayName,
          zoneName: this.zoneName,
        }));
      } catch {}
      this._pendingWebRTC.delete(pending.id);
      this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
    };

    dc.onmessage = (ev) => {
      const remoteId = pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`;
      if (typeof ev.data === 'string') {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === 'hello' && msg.peerId) {
            const peer = this.peers.get(remoteId);
            if (peer) {
              peer.displayName = msg.displayName || peer.displayName;
              peer.zoneName = msg.zoneName || peer.zoneName;
              peer.lastSeen = Date.now();
              this._emitEvent({ type: 'peer_updated', peer: this._serializePeer(peer), snapshot: this.snapshot() });
            }
          }
        } catch {}
        return;
      }
      const bytes = ev.data instanceof Uint8Array ? ev.data : new Uint8Array(ev.data);
      this._deliverRemoteFrame(remoteId, bytes);
    };

    dc.onclose = () => {
      const remoteId = pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`;
      const peer = this.peers.get(remoteId);
      if (peer && peer.transport === 'webrtc') {
        this._removePeer(remoteId);
      }
    };
  }

  _waitForIceGathering(pc, timeoutMs) {
    if (pc.iceGatheringState === 'complete') return Promise.resolve();
    return new Promise((resolve) => {
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        pc.removeEventListener?.('icegatheringstatechange', onState);
        resolve();
      };
      const onState = () => {
        if (pc.iceGatheringState === 'complete') finish();
      };
      const timer = setTimeout(finish, timeoutMs);
      pc.addEventListener?.('icegatheringstatechange', onState);
    });
  }

  // -------------------------------------------------------------------------
  // Same-Browser Multi-Tab BroadcastChannel Transport
  // -------------------------------------------------------------------------

  _broadcastHello(initial = false) {
    if (!this.running || !this._channel) return;
    try {
      this._channel.postMessage({
        type: 'hello',
        peerId: this.peerId,
        displayName: this.displayName,
        zoneName: this.zoneName,
        initial: Boolean(initial),
        ts: Date.now(),
      });
    } catch {}
  }

  _handleBroadcastMessage(msg) {
    if (!this.running || !msg || msg.peerId === this.peerId) return;

    if (msg.type === 'hello' || msg.type === 'hello-ack') {
      const isNew = !this.peers.has(msg.peerId);
      const peer = this._ensurePeer({
        peerId: msg.peerId,
        displayName: msg.displayName || 'Browser Tab Peer',
        zoneName: msg.zoneName || 'AfterTalk',
        transport: 'broadcast-channel',
        sendFrame: (frame) => {
          if (!this._channel) return;
          this._channel.postMessage({
            type: 'eth',
            peerId: this.peerId,
            targetPeerId: msg.peerId,
            frame,
          });
        },
        close: () => {},
      });
      peer.displayName = msg.displayName || peer.displayName;
      peer.zoneName = msg.zoneName || peer.zoneName;
      peer.lastSeen = Date.now();

      if (msg.type === 'hello' && (isNew || msg.initial) && this._channel) {
        try {
          this._channel.postMessage({
            type: 'hello-ack',
            peerId: this.peerId,
            displayName: this.displayName,
            zoneName: this.zoneName,
            ts: Date.now(),
          });
        } catch {}
      }
      if (isNew) {
        this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
      }
      return;
    }

    if (msg.type === 'bye') {
      this._removePeer(msg.peerId);
      return;
    }

    if (msg.type === 'eth' && msg.frame) {
      if (msg.targetPeerId && msg.targetPeerId !== this.peerId) return;
      const bytes = msg.frame instanceof Uint8Array ? msg.frame : new Uint8Array(msg.frame);
      // Auto-register tab peer if a frame arrives before hello
      if (!this.peers.has(msg.peerId)) {
        this._ensurePeer({
          peerId: msg.peerId,
          displayName: 'Browser Tab Peer',
          zoneName: 'AfterTalk',
          transport: 'broadcast-channel',
          sendFrame: (frame) => {
            this._channel?.postMessage({
              type: 'eth',
              peerId: this.peerId,
              targetPeerId: msg.peerId,
              frame,
            });
          },
          close: () => {},
        });
      }
      this._deliverRemoteFrame(msg.peerId, bytes);
    }
  }

  _pruneStaleTabPeers() {
    const now = Date.now();
    for (const [peerId, peer] of this.peers.entries()) {
      if (peer.transport === 'broadcast-channel' && now - peer.lastSeen > 12_000) {
        this._removePeer(peerId);
      }
    }
  }

  // -------------------------------------------------------------------------
  // L2 Switch Port Bridging with Split-Horizon Loop Prevention
  // -------------------------------------------------------------------------

  _ensurePeer({ peerId, displayName, zoneName, transport, sendFrame, close }) {
    const existing = this.peers.get(peerId);
    if (existing) {
      existing.lastSeen = Date.now();
      return existing;
    }
    const portId = `p2p:${peerId}`;
    const peer = {
      peerId,
      portId,
      displayName,
      zoneName,
      transport,
      connectedAt: Date.now(),
      lastSeen: Date.now(),
      txFrames: 0,
      rxFrames: 0,
      txBytes: 0,
      rxBytes: 0,
      sendFrame,
      close,
      detachSwitch: null,
    };
    // Attach a dedicated switch port for this remote peer.
    // Frames coming from local ports (AfterTalk, Classic Macs, vnet-router)
    // are forwarded to this peer; frames originating from another p2p:* port
    // are NOT re-relayed (split-horizon).
    peer.detachSwitch = this.ethSwitch.attach(portId, (frame) => {
      if (!this.running) return;
      // Split-horizon: do not forward frames currently being injected from any P2P peer.
      if (this._injectingFromPeer) return;
      peer.txFrames++;
      peer.txBytes += frame.byteLength;
      this.stats.txFrames++;
      this.stats.txBytes += frame.byteLength;
      try {
        peer.sendFrame(frame);
      } catch {}
    });
    this.peers.set(peerId, peer);
    return peer;
  }

  _deliverRemoteFrame(peerId, bytes) {
    if (!this.running || bytes.byteLength < 14) return;
    const peer = this.peers.get(peerId);
    if (!peer) return;
    peer.lastSeen = Date.now();
    peer.rxFrames++;
    peer.rxBytes += bytes.byteLength;
    this.stats.rxFrames++;
    this.stats.rxBytes += bytes.byteLength;

    this._injectingFromPeer = true;
    try {
      this.ethSwitch.send(peer.portId, bytes);
    } finally {
      this._injectingFromPeer = false;
    }
  }

  _removePeer(peerId) {
    const peer = this.peers.get(peerId);
    if (!peer) return;
    this.peers.delete(peerId);
    try { peer.detachSwitch?.(); } catch {}
    try { peer.close?.(); } catch {}
    this._emitEvent({ type: 'peer_disconnected', peerId, snapshot: this.snapshot() });
  }

  _serializePeer(peer) {
    return {
      peerId: peer.peerId,
      displayName: peer.displayName,
      zoneName: peer.zoneName,
      transport: peer.transport,
      connectedAt: peer.connectedAt,
      txFrames: peer.txFrames,
      rxFrames: peer.rxFrames,
      txBytes: peer.txBytes,
      rxBytes: peer.rxBytes,
    };
  }

  _emitEvent(event) {
    try {
      this.onEvent?.(event);
    } catch {}
  }

  /**
   * Returns a JSON-safe snapshot of the browser P2P peering fabric.
   */
  snapshot() {
    return {
      running: this.running,
      peerId: this.peerId,
      displayName: this.displayName,
      zoneName: this.zoneName,
      roomName: this.roomName,
      broadcastChannelAvailable: Boolean(this._BroadcastChannel),
      webrtcAvailable: Boolean(this._RTCPeerConnection),
      lastOfferCode: this._lastOfferCode,
      lastAnswerCode: this._lastAnswerCode,
      peers: Array.from(this.peers.values()).map((p) => this._serializePeer(p)),
      stats: { ...this.stats },
    };
  }
}
