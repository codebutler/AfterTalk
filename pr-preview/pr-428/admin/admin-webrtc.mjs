// admin-webrtc.mjs
// Browser-side ordered/reliable WebRTC `"admin"` DataChannel and optional LAN
// WSS `/ws` transport speaking the identical Plane 1 CBOR + Plane 2 Binary Tunnel
// protocol as `Sources/AfterTalkDaemon/RemoteAdminSession.swift`.

import { encodeControlFrame, decodeControlFrame } from './admin-cbor.mjs';

export class BrowserAdminTransport {
  constructor({ onEvent, onClose, onStateChange }) {
    this.onEvent = onEvent || (() => {});
    this.onClose = onClose || (() => {});
    this.onStateChange = onStateChange || (() => {});
    this.nextRequestID = 1;
    this.pending = new Map();
    this.ws = null;
    this.pc = null;
    this.adminChannel = null;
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
   * Connects to an optional air-gapped LAN HTTPS/WSS `/ws` fallback endpoint.
   */
  async connectWebSocket(wsURL) {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(wsURL);
      ws.binaryType = 'arraybuffer';
      ws.onopen = () => {
        this.ws = ws;
        this.onStateChange('connected');
        resolve();
      };
      ws.onerror = () => reject(new Error(`WebSocket connection to ${wsURL} failed.`));
      ws.onclose = () => {
        this.onStateChange('disconnected');
        this.onClose();
      };
      ws.onmessage = (ev) => {
        if (ev.data instanceof ArrayBuffer) {
          this._handleIncomingFrame(new Uint8Array(ev.data));
        }
      };
    });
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
