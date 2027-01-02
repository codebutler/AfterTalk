// admin-webrtc.mjs
// Browser-side ordered/reliable WebRTC `"admin"` DataChannel (signaled over
// real NIP-01 Nostr WebSocket relays) and direct LAN WSS `/ws` transport
// speaking the identical Plane 1 CBOR + Plane 2 Binary Tunnel protocol as
// `Sources/AfterTalkDaemon/RemoteAdminSession.swift`. The admin handshake encrypts everything on
// either of them (docs/P2P_PROTOCOL.md, section 10.1).

import { encodeControlFrame, decodeControlFrame } from './admin-cbor.mjs';
import {
  ClientHandshake,
  adminChannel,
  adminTopicTag,
  openAdminSignal,
  parseAdminPairingKey,
  readHandshakeAck,
  resolvePeerID,
  sealAdminSignal,
} from './admin-crypto.mjs';
import { equalBytes, openKeyCard, randomBytes } from './crypto/hybrid.mjs';
import { DEFAULT_NOSTR_RELAYS, buildSignedNostrEvent, keyCardTag } from './crypto/nostr.mjs';

export { DEFAULT_NOSTR_RELAYS };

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
    this._handshakeRejecter = null;
    /** Ends the wait for an answer from the relays. */
    this._signalingRejecter = null;
    this.isClosed = false;
    /** Encrypts everything once the handshake has agreed on keys. */
    this._secure = null;
  }

  /** Finds out which daemon to expect and how to prove access, without sending anything. */
  _resolveCredential({ adminKey = '', daemonPeerID = '' }) {
    const cleanedKey = (adminKey || '').replace(/\s+/g, '');
    if (cleanedKey) {
      const { daemonPeerID: peerID, oneTimeSecret } = parseAdminPairingKey(cleanedKey);
      return { daemonPeerID: peerID, oneTimeSecret };
    }
    const peerID = resolvePeerID(daemonPeerID);
    if (!peerID) {
      throw new Error('Paste an admin key or link to connect to this host for the first time.');
    }
    return { daemonPeerID: peerID, oneTimeSecret: null };
  }

  /**
   * Admin handshake, version 3 (docs/P2P_PROTOCOL.md, section 10.1): hello, signed challenge, proof,
   * reply. The page says nothing about itself before the daemon has proved that it holds the
   * expected keys, and from then on everything is encrypted. There is no fallback to an older
   * exchange.
   *
   * @param sendBytes Sends one frame on the connection.
   */
  async _authenticate({ sendBytes, identity, credential, clientLabel, timeoutMs }) {
    const handshake = new ClientHandshake({ identity, ...credential, clientLabel });
    const { secrets, proof } = await handshake.answerChallenge(
      await this._exchange(() => sendBytes(handshake.hello), timeoutMs),
    );
    this._secure = adminChannel(secrets, 'initiator', {
      send: sendBytes,
      receive: (frame) => this._handleFrame(frame),
      fail: (err) => {
        this._handshakeRejecter?.(err);
        this.close();
      },
    });
    return readHandshakeAck(await this._exchange(() => void this._secure.send(proof), timeoutMs));
  }

  /** Takes what arrives on the connection: records once the keys are agreed on, a clear frame before. */
  _handleBytes(bytes) {
    if (this._secure) this._secure.handleRecord(bytes);
    else this._handshakeResolver?.(bytes);
  }

  _handleFrame(frame) {
    if (this._handshakeResolver) this._handshakeResolver(frame);
    else this._handleIncomingFrame(frame);
  }

  /** Calls `send` and resolves with the next frame. Rejects on close and after `timeoutMs`. */
  _exchange(send, timeoutMs) {
    return new Promise((resolve, reject) => {
      const finish = (settle, value) => {
        clearTimeout(timer);
        this._handshakeResolver = null;
        this._handshakeRejecter = null;
        settle(value);
      };
      const timer = setTimeout(
        () => finish(reject, new Error('Timed out waiting for admin handshake reply.')), timeoutMs,
      );
      this._handshakeResolver = (frame) => finish(resolve, frame);
      this._handshakeRejecter = (err) => finish(reject, err);
      try {
        send();
      } catch (err) {
        finish(reject, err);
      }
    });
  }

  /**
   * Connects to a remote headless AfterTalk daemon over REAL Nostr NIP-01
   * WebSocket signaling + REAL WebRTC DTLS 1.2 / SCTP `"admin"` DataChannel,
   * performs the admin handshake and fetches live `DaemonRuntimeStatus` via Plane 1 CBOR `getStatus` RPC.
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
    const credential = this._resolveCredential({ adminKey, daemonPeerID });
    const { daemonPeerID: daemonID } = credential;

    const effectiveRelays = (Array.isArray(relays) && relays.length > 0) ? relays : DEFAULT_NOSTR_RELAYS;
    const allLoopback = effectiveRelays.every(isLoopbackRelay);
    const effectiveIceServers = Array.isArray(iceServers)
      ? iceServers
      : (allLoopback ? [] : DEFAULT_STUN_SERVERS);

    const topicTag = adminTopicTag(daemonID);
    const keyCardTopic = keyCardTag(daemonID);

    // 1. Create RTCPeerConnection + ordered/reliable `"admin"` DataChannel and gather ICE into SDP offer
    this.pc = new RTCPeerConnection({ iceServers: effectiveIceServers });
    this.pc.onconnectionstatechange = () => {
      // A host that is gone without a goodbye does not close the channel.
      if (this.pc?.connectionState === 'failed') this.close();
    };
    this.adminChannel = this.pc.createDataChannel('admin', { ordered: true });
    this.adminChannel.binaryType = 'arraybuffer';

    let channelOpenedResolve;
    let channelOpenedReject;
    const channelOpened = new Promise((resolve, reject) => {
      channelOpenedResolve = resolve;
      channelOpenedReject = reject;
    });
    // Nobody waits for it when signaling fails first.
    channelOpened.catch(() => {});

    this.adminChannel.onopen = () => {
      channelOpenedResolve?.();
    };
    this.adminChannel.onerror = () => {
      channelOpenedReject?.(new Error('WebRTC admin DataChannel error.'));
    };
    this.adminChannel.onclose = () => {
      channelOpenedReject?.(new Error('WebRTC admin DataChannel closed before opening.'));
      this._handshakeRejecter?.(new Error('The remote host closed the connection during the handshake.'));
      this.close();
    };
    this.adminChannel.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) this._handleBytes(new Uint8Array(ev.data));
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

    // 2. Exchange offer/answer over Nostr NIP-01 WebSocket relay(s). The offer is encrypted to the
    //    daemon's keys, which its key card on the relays holds (section 3.2.1).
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
        let daemonKeys = null;
        let offerHash = null;
        let offerFrame = null;
        const timer = setTimeout(() => done(new Error(daemonKeys
          ? 'Timed out waiting for the remote host. Check that it is running and still has this key or invite.'
          : 'The keys of the remote host are not on the relays. Check that it is running, is up to date, and uses the same relays.',
        )), timeoutMs);

        const done = (err, sdp) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          this._signalingRejecter = null;
          if (err) reject(err);
          else resolve(sdp);
        };
        this._signalingRejecter = done;

        const sendOffer = async (keys) => {
          daemonKeys = keys;
          const offer = await sealAdminSignal(
            { kind: 'admin_offer', sdp: offerSDP, oneTimeSecret: credential.oneTimeSecret }, identity.keys, keys,
          );
          offerHash = offer.hash;
          offerFrame = buildSignedNostrEvent({
            secretKey32: randomBytes(32), kind: 20000, topicTag, content: offer.content,
          }).frame;
          for (const sock of relaySockets) {
            if (sock.readyState === WebSocket.OPEN) sock.send(offerFrame);
          }
        };

        const handleEvent = async (event) => {
          const topic = Array.isArray(event.tags)
            ? event.tags.find((tag) => Array.isArray(tag) && tag[0] === 't')?.[1]
            : null;
          if (topic === keyCardTopic) {
            const keys = await openKeyCard(event.content, daemonID);
            // Several relays send the same card.
            if (keys && !daemonKeys) await sendOffer(keys);
          } else if (topic === topicTag && offerHash) {
            // Anyone can post to this topic. Skip what the daemon did not sign for this offer, so
            // that a forged answer cannot end the attempt before the real one arrives.
            const answer = await openAdminSignal(event.content, identity.keys, daemonKeys);
            if (answer?.kind === 'admin_answer' && answer.offerHash && equalBytes(answer.offerHash, offerHash)) {
              done(null, answer.sdp);
            }
          }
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
            // The daemon's clock may be behind this one; the check of the offer hash sorts out old answers.
            const since = Math.floor(Date.now() / 1000) - 300;
            sock.send(JSON.stringify(['REQ', 'answers', { kinds: [20000], '#t': [topicTag], since }]));
            sock.send(JSON.stringify(['REQ', 'keys', { kinds: [30078], '#t': [keyCardTopic] }]));
            if (offerFrame) sock.send(offerFrame);
          };

          sock.onmessage = (ev) => {
            if (typeof ev.data !== 'string' || settled) return;
            let message;
            try { message = JSON.parse(ev.data); } catch { return; }
            const event = Array.isArray(message) && message[0] === 'EVENT' ? message[2] : null;
            if (typeof event?.content === 'string') handleEvent(event).catch(done);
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

    // 3. Perform the admin handshake over the `"admin"` DataChannel
    const channel = this.adminChannel;
    let ack;
    try {
      ack = await this._authenticate({
        sendBytes: (bytes) => channel.send(bytes), identity, credential, clientLabel, timeoutMs,
      });
    } catch (err) {
      this.close();
      throw err;
    }

    this.onStateChange('connected');
    const status = await this.getStatus();
    return {
      ack,
      status,
    };
  }

  /**
   * Connects to a direct LAN HTTPS/WSS `/ws` endpoint, performs the
   * admin handshake and fetches the live `DaemonRuntimeStatus` via Plane 1 CBOR `getStatus` RPC.
   */
  async connectAndHandshakeWebSocket({
    wsURL,
    identity,
    adminKey = '',
    daemonPeerID = '',
    clientLabel = 'Browser Admin',
    timeoutMs = 20000,
  }) {
    const credential = this._resolveCredential({ adminKey, daemonPeerID });

    const ws = new WebSocket(wsURL);
    ws.binaryType = 'arraybuffer';
    ws.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) this._handleBytes(new Uint8Array(ev.data));
    };

    let ack;
    try {
      await new Promise((resolve, reject) => {
        ws.onopen = resolve;
        ws.onerror = () => reject(new Error(`WebSocket connection to ${wsURL} failed.`));
        ws.onclose = (ev) => reject(new Error(`WebSocket closed during handshake (code ${ev.code}).`));
      });
      this.ws = ws;
      ws.onerror = null;
      ws.onclose = (ev) => {
        this._handshakeRejecter?.(new Error(`WebSocket closed during handshake (code ${ev.code}).`));
        this.close();
      };
      ack = await this._authenticate({
        sendBytes: (bytes) => ws.send(bytes), identity, credential, clientLabel, timeoutMs,
      });
    } catch (err) {
      try { ws.close(); } catch {}
      this.close();
      throw err;
    }

    this.onStateChange('connected');
    const status = await this.getStatus();
    return {
      ack,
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

  /** Encrypts and sends one frame. */
  sendFrame(frame) {
    const isOpen = this.adminChannel?.readyState === 'open' || this.ws?.readyState === WebSocket.OPEN;
    if (!isOpen || !this._secure) throw new Error('Admin transport is not open.');
    void this._secure.send(frame);
  }

  /**
   * Asks the daemon to start, stop or restart one of its services.
   * @param {'start' | 'stop' | 'restart'} action
   */
  async serviceAction(serviceID, action) {
    const request = {
      start: { startConfiguredService: { serviceID } },
      stop: { stopService: { serviceID } },
      restart: { restartService: { serviceID } },
    }[action];
    if (!request) throw new Error(`Unknown action: ${action}`);
    const resp = await this.callControl(request);
    if (resp?.error) throw new Error(resp.error.message || 'The remote host refused this.');
  }

  /** The daemon's `DaemonRuntimeStatus` now. */
  async getStatus() {
    const resp = await this.callControl({ getStatus: {} });
    if (resp?.error) throw new Error(resp.error.message || 'The remote host gave no status.');
    return resp?.status?._0 || null;
  }

  /** @param timeoutMs Starting a service can take a while, but a host that is gone never answers. */
  callControl(requestObj, timeoutMs = 60000) {
    const id = this.nextRequestID++;
    const frame = encodeControlFrame({ request: { id, request: requestObj } });
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error('The remote host did not answer.'));
      }, timeoutMs);
      const settle = (done) => (value) => {
        clearTimeout(timer);
        done(value);
      };
      this.pending.set(id, { resolve: settle(resolve), reject: settle(reject) });
      try {
        this.sendFrame(frame);
      } catch (err) {
        this.pending.delete(id);
        clearTimeout(timer);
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

  /** Ends the connection and everything that waits for it. Also called when the other side ended it. */
  close() {
    if (this.isClosed) return;
    this.isClosed = true;
    const closed = new Error('Admin session closed.');
    this._signalingRejecter?.(closed);
    this._handshakeRejecter?.(closed);
    for (const { reject } of this.pending.values()) {
      reject(closed);
    }
    this.pending.clear();
    this._secure = null;
    if (this.adminChannel) { try { this.adminChannel.close(); } catch {} this.adminChannel = null; }
    if (this.pc) { try { this.pc.close(); } catch {} this.pc = null; }
    if (this.ws) { try { this.ws.close(); } catch {} this.ws = null; }
    this.onStateChange('disconnected');
    this.onClose();
  }
}
