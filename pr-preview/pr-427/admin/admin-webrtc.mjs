// admin-webrtc.mjs
// Browser-side ordered/reliable WebRTC `"admin"` DataChannel and air-gapped LAN
// WSS `/ws` transport speaking the identical Plane 1 CBOR + Plane 2 Binary Tunnel
// protocol as `Sources/AfterTalkDaemon/RemoteAdminSession.swift`.

import { cborEncode, cborDecode, encodeControlFrame, decodeControlFrame } from './admin-cbor.mjs';
import {
  parseAdminPairingKey,
  computePairingHMAC,
  computePairingTranscript,
  computeAuthTranscript,
  resolvePeerPublicKeyBytes,
  signEd25519,
} from './admin-crypto.mjs';

export class BrowserAdminTransport {
  constructor({ onEvent, onClose, onStateChange } = {}) {
    this.onEvent = onEvent || (() => {});
    this.onClose = onClose || (() => {});
    this.onStateChange = onStateChange || (() => {});
    this.nextRequestID = 1;
    this.pending = new Map();
    this.ws = null;
    this.pc = null;
    this.adminChannel = null;
    this._handshakeResolver = null;
  }

  /**
   * Opens a browser WebRTC PeerConnection with an ordered, reliable `"admin"`
   * DataChannel alongside standard STUN servers (ready for Nostr SDP exchange).
   */
  async createWebRTCOffer({ stunURLs = ['stun:stun.l.google.com:19302', 'stun:stun.cloudflare.com:3478'] } = {}) {
    this.pc = new RTCPeerConnection({
      iceServers: stunURLs.map((urls) => ({ urls })),
    });
    this.adminChannel = this.pc.createDataChannel('admin', {
      ordered: true,
    });
    this.adminChannel.binaryType = 'arraybuffer';
    this.adminChannel.onopen = () => this.onStateChange('connected');
    this.adminChannel.onclose = () => {
      this.onStateChange('disconnected');
      this.onClose();
    };
    this.adminChannel.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        this._handleIncomingFrame(new Uint8Array(ev.data));
      }
    };

    const offer = await this.pc.createOffer();
    await this.pc.setLocalDescription(offer);
    return this.pc.localDescription.sdp;
  }

  /**
   * Connects to an air-gapped LAN HTTPS/WSS `/ws` endpoint, performs the real
   * CBOR `AdminDirectHandshake` (either single-use `pair` or mutual Ed25519 `auth`),
   * and fetches the live `DaemonRuntimeStatus` via Plane 1 CBOR `getStatus` RPC.
   */
  async connectAndHandshakeWebSocket({
    wsURL,
    identity,
    adminKey = '',
    daemonPeerID = '',
    clientLabel = 'Browser Admin',
  }) {
    const cleanedKey = (adminKey || '').replace(/\s+/g, '');
    let handshakeObj;
    if (cleanedKey) {
      const parsed = parseAdminPairingKey(cleanedKey);
      const nonce = crypto.getRandomValues(new Uint8Array(32));
      const hmacProof = await computePairingHMAC(
        parsed.oneTimeSecret,
        identity.publicKeyBytes,
        parsed.daemonPubKey,
        nonce,
      );
      const transcript = await computePairingTranscript(
        identity.publicKeyBytes,
        parsed.daemonPubKey,
        nonce,
        hmacProof,
      );
      const signature = await signEd25519(identity, transcript);
      handshakeObj = {
        pair: {
          _0: {
            client_peer_id: identity.peerCode,
            client_public_key_hex: identity.peerID,
            client_fingerprint: identity.fingerprint,
            client_label: clientLabel,
            daemon_peer_id: parsed.daemonPeerID,
            nonce,
            one_time_secret: parsed.oneTimeSecret,
            hmac_proof: hmacProof,
            signature,
            timestamp: Date.now() / 1000,
          },
        },
      };
    } else {
      const daemonPub = resolvePeerPublicKeyBytes(daemonPeerID);
      if (!daemonPub) {
        throw new Error('Paste a single-use aftadmin1... pairing key to connect to this host for the first time.');
      }
      const nonce = crypto.getRandomValues(new Uint8Array(32));
      const transcript = computeAuthTranscript(identity.publicKeyBytes, daemonPub, nonce);
      const signature = await signEd25519(identity, transcript);
      handshakeObj = {
        auth: {
          clientPeerID: identity.peerCode,
          clientPublicKeyHex: identity.peerID,
          nonce,
          signature,
        },
      };
    }

    const handshakeBytes = cborEncode(handshakeObj);
    const ack = await new Promise((resolve, reject) => {
      let settled = false;
      const fail = (err) => {
        if (settled) return;
        settled = true;
        this._handshakeResolver = null;
        reject(err);
      };

      const ws = new WebSocket(wsURL);
      ws.binaryType = 'arraybuffer';
      this._handshakeResolver = (frameBytes) => {
        if (settled) return;
        settled = true;
        this._handshakeResolver = null;
        try {
          resolve(cborDecode(frameBytes));
        } catch (err) {
          reject(err);
        }
      };

      ws.onopen = () => {
        this.ws = ws;
        ws.send(handshakeBytes);
      };
      ws.onerror = () => fail(new Error(`WebSocket connection to ${wsURL} failed.`));
      ws.onclose = (ev) => {
        if (!settled) {
          fail(new Error(`WebSocket closed during handshake (code ${ev.code}).`));
          return;
        }
        this.onStateChange('disconnected');
        this.onClose();
      };
      ws.onmessage = (ev) => {
        if (ev.data instanceof ArrayBuffer) {
          const bytes = new Uint8Array(ev.data);
          if (this._handshakeResolver) {
            const cb = this._handshakeResolver;
            cb(bytes);
            return;
          }
          this._handleIncomingFrame(bytes);
        }
      };
    });

    if (ack && ack.rejected) {
      const reason = typeof ack.rejected === 'string'
        ? ack.rejected
        : (ack.rejected._0 || 'Daemon rejected admin handshake.');
      this.close();
      throw new Error(reason);
    }
    if (!ack || !ack.accepted) {
      this.close();
      throw new Error('Unexpected handshake reply from daemon.');
    }

    this.onStateChange('connected');
    const statusResp = await this.callControl({ getStatus: {} });
    const status = statusResp?.status?._0 || null;
    return {
      ack: ack.accepted,
      status,
    };
  }

  sendRawFrame(bytes) {
    if (this.adminChannel && this.adminChannel.readyState === 'open') {
      this.adminChannel.send(bytes);
      return;
    }
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.ws.send(bytes);
      return;
    }
    throw new Error('Admin transport is not open.');
  }

  callControl(requestObj) {
    const id = this.nextRequestID++;
    const frame = encodeControlFrame({ request: { id, request: requestObj } });
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      try {
        this.sendRawFrame(frame);
      } catch (err) {
        this.pending.delete(id);
        reject(err);
      }
    });
  }

  _handleIncomingFrame(bytes) {
    if (!bytes || bytes.length === 0) return;
    if (bytes[0] === 0x01) {
      try {
        const env = decodeControlFrame(bytes);
        if (env && env.response && this.pending.has(env.response.id)) {
          const { resolve } = this.pending.get(env.response.id);
          this.pending.delete(env.response.id);
          resolve(env.response.response);
        } else if (env && env.event) {
          this.onEvent(env.event);
        }
      } catch {
        // Ignore malformed control frames
      }
    }
  }

  close() {
    for (const { reject } of this.pending.values()) {
      reject(new Error('Admin session closed.'));
    }
    this.pending.clear();
    if (this.adminChannel) { try { this.adminChannel.close(); } catch {} this.adminChannel = null; }
    if (this.pc) { try { this.pc.close(); } catch {} this.pc = null; }
    if (this.ws) { try { this.ws.close(); } catch {} this.ws = null; }
  }
}
