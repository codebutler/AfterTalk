// admin-webrtc.mjs
// Browser-side ordered/reliable WebRTC `"admin"` DataChannel (signaled over
// real NIP-01 Nostr WebSocket relays) and direct LAN WSS `/ws` transport
// speaking the identical Plane 1 CBOR + Plane 2 Binary Tunnel protocol as
// `Sources/AfterTalkDaemon/RemoteAdminSession.swift`.

import { cborEncode, cborDecode, encodeControlFrame, decodeControlFrame } from './admin-cbor.mjs';
import {
  parseAdminPairingKey,
  computePairingHMAC,
  computePairingTranscript,
  computeAuthTranscript,
  resolvePeerPublicKeyBytes,
  signEd25519,
  bytesToHex,
  computeAdminTopicTag,
  makeSignedNostrEventFrame,
} from './admin-crypto.mjs';

export const DEFAULT_NOSTR_RELAYS = [
  'wss://relay.damus.io',
  'wss://nos.lol',
  'wss://relay.primal.net',
];

/**
 * Relays for the admin sign-in: those the hosting page sets in `__AFTERTALK_NOSTR_RELAYS__`, or
 * the defaults. The URL does not count: a link could otherwise send the sign-in through relays
 * that its author controls.
 */
export function configuredNostrRelays(win) {
  const configured = win.__AFTERTALK_NOSTR_RELAYS__;
  return Array.isArray(configured) && configured.length > 0 ? configured : DEFAULT_NOSTR_RELAYS;
}

export const DEFAULT_STUN_SERVERS = [
  { urls: 'stun:stun.l.google.com:19302' },
  { urls: 'stun:stun.cloudflare.com:3478' },
];

function isLoopbackRelay(urlStr) {
  try {
    const h = new URL(urlStr).hostname.toLowerCase();
    return h === '127.0.0.1' || h === 'localhost' || h === '::1' || h === '[::1]';
  } catch {
    return false;
  }
}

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

  async _buildHandshakeBytes({ identity, adminKey = '', daemonPeerID = '', clientLabel = 'Browser Admin' }) {
    const cleanedKey = (adminKey || '').replace(/\s+/g, '');
    let handshakeObj;
    let daemonPeerIDHex = '';

    if (cleanedKey) {
      const parsed = parseAdminPairingKey(cleanedKey);
      daemonPeerIDHex = parsed.daemonPeerID.toLowerCase();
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
        throw new Error('Paste an admin key or link to connect to this host for the first time.');
      }
      daemonPeerIDHex = bytesToHex(daemonPub);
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

    return {
      daemonPeerIDHex,
      handshakeBytes: cborEncode(handshakeObj),
    };
  }

  /**
   * Connects to a remote headless AfterTalk daemon over REAL Nostr NIP-01
   * WebSocket signaling + REAL WebRTC DTLS 1.2 / SCTP `"admin"` DataChannel,
   * performs the CBOR `AdminDirectHandshake` (`pair` or mutual Ed25519 `auth`),
   * and fetches live `DaemonRuntimeStatus` via Plane 1 CBOR `getStatus` RPC.
   */
  async connectAndHandshakeP2P({
    relays = DEFAULT_NOSTR_RELAYS,
    iceServers = null,
    identity,
    adminKey = '',
    daemonPeerID = '',
    clientLabel = 'Browser Admin',
    timeoutMs = 20000,
  }) {
    const { daemonPeerIDHex, handshakeBytes } = await this._buildHandshakeBytes({
      identity,
      adminKey,
      daemonPeerID,
      clientLabel,
    });

    const effectiveRelays = (Array.isArray(relays) && relays.length > 0) ? relays : DEFAULT_NOSTR_RELAYS;
    const allLoopback = effectiveRelays.every(isLoopbackRelay);
    const effectiveIceServers = Array.isArray(iceServers)
      ? iceServers
      : (allLoopback ? [] : DEFAULT_STUN_SERVERS);

    const topicTag = await computeAdminTopicTag(daemonPeerIDHex);
    const sessionID = (typeof crypto.randomUUID === 'function')
      ? crypto.randomUUID().toLowerCase()
      : bytesToHex(crypto.getRandomValues(new Uint8Array(16)));
    const nostrSecret = crypto.getRandomValues(new Uint8Array(32));

    // 1. Create RTCPeerConnection + ordered/reliable `"admin"` DataChannel and gather ICE into SDP offer
    this.pc = new RTCPeerConnection({ iceServers: effectiveIceServers });
    this.adminChannel = this.pc.createDataChannel('admin', { ordered: true });
    this.adminChannel.binaryType = 'arraybuffer';

    let channelOpenedResolve;
    let channelOpenedReject;
    const channelOpened = new Promise((resolve, reject) => {
      channelOpenedResolve = resolve;
      channelOpenedReject = reject;
    });

    this.adminChannel.onopen = () => {
      channelOpenedResolve?.();
    };
    this.adminChannel.onerror = () => {
      channelOpenedReject?.(new Error('WebRTC admin DataChannel error.'));
    };
    this.adminChannel.onclose = () => {
      channelOpenedReject?.(new Error('WebRTC admin DataChannel closed before opening.'));
      this.onStateChange('disconnected');
      this.onClose();
    };
    this.adminChannel.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        const bytes = new Uint8Array(ev.data);
        if (this._handshakeResolver) {
          const cb = this._handshakeResolver;
          this._handshakeResolver = null;
          cb(bytes);
          return;
        }
        this._handleIncomingFrame(bytes);
      }
    };

    const offer = await this.pc.createOffer();
    await this.pc.setLocalDescription(offer);

    // Wait for ICE gathering to finish (or 1500ms budget) so full SDP includes host/srflx candidates
    await new Promise((resolve) => {
      if (this.pc.iceGatheringState === 'complete') {
        resolve();
        return;
      }
      const timer = setTimeout(resolve, 1500);
      const onGather = () => {
        if (this.pc && this.pc.iceGatheringState === 'complete') {
          clearTimeout(timer);
          this.pc.removeEventListener('icegatheringstatechange', onGather);
          resolve();
        }
      };
      this.pc.addEventListener('icegatheringstatechange', onGather);
    });

    const offerSDP = this.pc.localDescription.sdp;
    const offerPayload = JSON.stringify({
      v: 1,
      kind: 'admin_offer',
      session_id: sessionID,
      from_peer_id: identity.peerID.toLowerCase(),
      to_peer_id: daemonPeerIDHex,
      sdp: offerSDP,
    });
    const signedOffer = await makeSignedNostrEventFrame({
      secretKey32: nostrSecret,
      kind: 20000,
      topicTag,
      content: offerPayload,
    });

    // 2. Exchange offer/answer over Nostr NIP-01 WebSocket relay(s)
    const relaySockets = [];
    const closeRelays = () => {
      for (const sock of relaySockets) {
        try { sock.close(); } catch {}
      }
      relaySockets.length = 0;
    };

    let answerSDP;
    try {
      answerSDP = await new Promise((resolve, reject) => {
        let settled = false;
        let openCount = 0;
        let closedCount = 0;
        const subID = `aft-${topicTag.slice(0, 12)}`;
        const timer = setTimeout(() => {
          if (settled) return;
          settled = true;
          reject(new Error('Timed out waiting for remote host over P2P signaling.'));
        }, timeoutMs);

        const done = (err, sdp) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          if (err) reject(err);
          else resolve(sdp);
        };

        for (const relayURL of effectiveRelays) {
          let sock;
          try {
            sock = new WebSocket(relayURL);
          } catch {
            closedCount++;
            if (closedCount >= effectiveRelays.length && openCount === 0) {
              done(new Error(`Could not connect to Nostr relay ${relayURL}.`));
            }
            continue;
          }
          relaySockets.push(sock);

          sock.onopen = () => {
            openCount++;
            const since = Math.floor(Date.now() / 1000) - 5;
            sock.send(JSON.stringify(['REQ', subID, { kinds: [20000], '#t': [topicTag], since }]));
            sock.send(signedOffer.frame);
          };

          sock.onmessage = (ev) => {
            if (typeof ev.data !== 'string') return;
            let arr;
            try { arr = JSON.parse(ev.data); } catch { return; }
            if (!Array.isArray(arr) || arr.length < 3 || arr[0] !== 'EVENT') return;
            const nostrEv = arr[2];
            if (!nostrEv || typeof nostrEv.content !== 'string') return;
            let msg;
            try { msg = JSON.parse(nostrEv.content); } catch { return; }
            if (
              msg &&
              msg.v === 1 &&
              msg.kind === 'admin_answer' &&
              msg.session_id === sessionID &&
              String(msg.to_peer_id || '').toLowerCase() === identity.peerID.toLowerCase() &&
              typeof msg.sdp === 'string'
            ) {
              done(null, msg.sdp);
            }
          };

          sock.onerror = () => {};
          sock.onclose = () => {
            closedCount++;
            if (closedCount >= effectiveRelays.length && !settled) {
              done(new Error('All Nostr relays closed before receiving WebRTC answer.'));
            }
          };
        }
      });

      await this.pc.setRemoteDescription({ type: 'answer', sdp: answerSDP });

      await Promise.race([
        channelOpened,
        new Promise((_, reject) =>
          setTimeout(() => reject(new Error('Timed out waiting for WebRTC admin DataChannel to open.')), timeoutMs),
        ),
      ]);
    } catch (err) {
      closeRelays();
      this.close();
      throw err;
    }

    // Signaling is complete — close relay sockets now that WebRTC DTLS-SCTP is live.
    closeRelays();

    // 3. Perform CBOR AdminDirectHandshake over the DTLS-encrypted `"admin"` DataChannel
    const ack = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this._handshakeResolver = null;
        reject(new Error('Timed out waiting for admin handshake reply.'));
      }, timeoutMs);
      this._handshakeResolver = (frameBytes) => {
        clearTimeout(timer);
        try {
          resolve(cborDecode(frameBytes));
        } catch (e) {
          reject(e);
        }
      };
      try {
        this.adminChannel.send(handshakeBytes);
      } catch (e) {
        clearTimeout(timer);
        this._handshakeResolver = null;
        reject(e);
      }
    });

    if (ack && ack.rejected) {
      const reason = typeof ack.rejected === 'string'
        ? ack.rejected
        : (ack.rejected._0 || 'Remote host rejected admin handshake.');
      this.close();
      throw new Error(reason);
    }
    if (!ack || !ack.accepted) {
      this.close();
      throw new Error('Unexpected handshake reply from remote host.');
    }

    this.onStateChange('connected');
    const statusResp = await this.callControl({ getStatus: {} });
    const status = statusResp?.status?._0 || null;
    return {
      ack: ack.accepted,
      status,
    };
  }

  /**
   * Connects to a direct LAN HTTPS/WSS `/ws` endpoint, performs the real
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
    const { handshakeBytes } = await this._buildHandshakeBytes({
      identity,
      adminKey,
      daemonPeerID,
      clientLabel,
    });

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
        : (ack.rejected._0 || 'Remote host rejected admin handshake.');
      this.close();
      throw new Error(reason);
    }
    if (!ack || !ack.accepted) {
      this.close();
      throw new Error('Unexpected handshake reply from remote host.');
    }

    this.onStateChange('connected');
    const statusResp = await this.callControl({ getStatus: {} });
    const status = statusResp?.status?._0 || null;
    return {
      ack: ack.accepted,
      status,
    };
  }

  /**
   * Lists a directory on the remote daemon host over the live CBOR control plane.
   */
  async browseHostPath(path = null) {
    const resp = await this.callControl({ browseHostPath: { path: path || null } });
    if (resp?.error) {
      throw new Error(resp.error.message || 'Remote folder browse failed.');
    }
    return resp?.hostDirectory?._0 || null;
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
