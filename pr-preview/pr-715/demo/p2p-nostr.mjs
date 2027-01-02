// p2p-nostr.mjs
// Browser-native Nostr NIP-01 WebSocket relay pool for AfterTalk P2P signaling,
// 100% wire-compatible with native Swift `NostrRelayPool` in
// `Sources/AppleTalkP2P/TrysteroSignaling.swift` (ZERO Wisp dependency!).
//
// Connects directly to public Nostr relays (`TrysteroTopics.defaultRelays`) via
// standard browser `WebSocket`, handles multi-relay event deduplication, clean
// exponential reconnect backoff, and supports `?offline=1` / `?nonostr=1` and
// injectable `WebSocketImpl` for deterministic offline unit & CI tests.

import {
  DEFAULT_NOSTR_RELAYS,
  buildSignedNostrEvent,
  randomBytes,
  verifyNostrEvent,
} from './p2p-crypto.mjs';

const MAX_SEEN_IDS = 4096;
/** Largest relay message handled, as in native `NostrWSHandler`. */
const MAX_MESSAGE_CHARS = 1 << 20;
const RECONNECT_BASE_MS = 2000;
const RECONNECT_MAX_MS = 15000;

export function makeSubscribeFrame(subId, topicTag, since = null) {
  const filter = { kinds: [20000, 30078], '#t': [topicTag] };
  if (typeof since === 'number' && Number.isFinite(since)) {
    filter.since = Math.trunc(since);
  }
  return JSON.stringify(['REQ', subId, filter]);
}

export function makeCloseFrame(subId) {
  return JSON.stringify(['CLOSE', subId]);
}

export function parseNostrEventFrame(text) {
  if (typeof text !== 'string' || !text.startsWith('[')) return null;
  let arr;
  try {
    arr = JSON.parse(text);
  } catch {
    return null;
  }
  if (!Array.isArray(arr) || arr.length < 3 || arr[0] !== 'EVENT') return null;
  const obj = arr[2];
  if (!obj || typeof obj !== 'object') return null;
  if (typeof obj.id !== 'string' || typeof obj.content !== 'string' || !Array.isArray(obj.tags)) {
    return null;
  }
  const tTagEntry = obj.tags.find((t) => Array.isArray(t) && t.length >= 2 && t[0] === 't');
  if (!tTagEntry || typeof tTagEntry[1] !== 'string') return null;
  const createdAt = typeof obj.created_at === 'number'
    ? Math.trunc(obj.created_at)
    : Math.floor(Date.now() / 1000);
  return {
    id: obj.id,
    topicTag: tTagEntry[1],
    content: obj.content,
    createdAt,
    kind: obj.kind,
    pubkey: obj.pubkey,
    event: obj,
  };
}

const CONFIRMATION_TIMEOUT_MS = 5000;

/** A relay's answer to a published event: `["OK", <event id>, <true|false>, <message>]` (NIP-01). */
function parseNostrOKFrame(text) {
  try {
    const frame = JSON.parse(text);
    if (!Array.isArray(frame) || frame[0] !== 'OK' || typeof frame[1] !== 'string') return null;
    return { id: frame[1], accepted: frame[2] === true };
  } catch {
    return null;
  }
}

/**
 * Multi-relay NIP-01 Nostr signaling pool matching `Sources/AppleTalkP2P/TrysteroSignaling.swift`.
 */
/**
 * The end of a subscription by the relay: `["CLOSED", <subscription id>, <reason>]` (NIP-01).
 * @returns {{ subId: string, reason: string } | null}
 */
export function parseNostrClosedFrame(text) {
  if (!text.includes('"CLOSED"')) return null; // Most frames are events, which are parsed elsewhere
  try {
    const frame = JSON.parse(text);
    if (!Array.isArray(frame) || frame[0] !== 'CLOSED' || typeof frame[1] !== 'string') return null;
    return { subId: frame[1], reason: String(frame[2] ?? '') };
  } catch {
    return null;
  }
}

export class NostrRelayPool {
  /**
   * @param {object} [opts]
   * @param {string[]} [opts.relays]
   * @param {boolean} [opts.disabled=false]
   * @param {typeof WebSocket|null} [opts.WebSocketImpl]
   * @param {(ev: { id: string, topicTag: string, content: string, createdAt: number, relayUrl: string }) => void} [opts.onEvent]
   * @param {(statuses: Array<object>) => void} [opts.onStatusChange]
   * @param {Uint8Array} [opts.ephemeralNostrSecret]
   * @param {number} [opts.resubscribePauseMs=30000] Before a subscription that a relay has ended is opened again.
   *   It doubles each time, up to 16 times as long.
   */
  constructor(opts = {}) {
    const rawRelays = Array.isArray(opts.relays) && opts.relays.length > 0
      ? opts.relays
      : DEFAULT_NOSTR_RELAYS;
    this.relays = rawRelays
      .map((u) => String(u || '').trim())
      .filter((u) => /^wss?:\/\//i.test(u));
    if (this.relays.length === 0) {
      this.relays = [...DEFAULT_NOSTR_RELAYS];
    }

    this.disabled = Boolean(opts.disabled);
    this._WebSocket = opts.WebSocketImpl !== undefined
      ? opts.WebSocketImpl
      : (globalThis.WebSocket ?? null);
    this.onEvent = opts.onEvent ?? null;
    this.onStatusChange = opts.onStatusChange ?? null;
    this._ephemeralSecret = opts.ephemeralNostrSecret ?? randomBytes(32);
    this._resubscribePauseMs = opts.resubscribePauseMs ?? 30_000;

    this.running = false;
    /** @type {Map<string, number|null>} topicTag -> since */
    this._subscriptions = new Map();
    /** @type {Map<string, object>} url -> relay slot */
    this._slots = new Map();
    this._seenIds = new Set();
    this._seenOrder = [];
    /** @type {Map<string, { slots: Set<object>, settle: (accepted: boolean) => void }>} event id -> relays that have not answered */
    this._confirmations = new Map();

    for (const url of this.relays) {
      this._slots.set(url, this._makeSlot(url));
    }
  }

  _makeSlot(url) {
    return {
      url,
      ws: null,
      state: 'disconnected',
      lastError: null,
      lastConnectedAt: null,
      eventsReceived: 0,
      eventsPublished: 0,
      reconnectTimer: null,
      reconnectAttempts: 0,
    };
  }

  /**
   * Replaces the configured relay list (reconnecting cleanly if currently running).
   * @param {string[]} nextRelays
   */
  setRelays(nextRelays) {
    const cleaned = (Array.isArray(nextRelays) ? nextRelays : [])
      .map((u) => String(u || '').trim())
      .filter((u) => /^wss?:\/\//i.test(u));
    const effective = cleaned.length > 0 ? cleaned : [...DEFAULT_NOSTR_RELAYS];
    if (effective.length === this.relays.length && effective.every((u, i) => u === this.relays[i])) {
      return;
    }
    const wasRunning = this.running;
    if (wasRunning) this.stop();
    this.relays = effective;
    this._slots.clear();
    for (const url of this.relays) {
      this._slots.set(url, this._makeSlot(url));
    }
    if (wasRunning) this.start();
  }

  start() {
    if (this.running) return;
    this.running = true;
    if (this.disabled || !this._WebSocket) {
      this._emitStatus();
      return;
    }
    for (const slot of this._slots.values()) {
      this._connectSlot(slot);
    }
    this._emitStatus();
  }

  stop() {
    if (!this.running) return;
    this.running = false;
    for (const waiting of Array.from(this._confirmations.values())) waiting.settle(false);
    for (const slot of this._slots.values()) {
      if (slot.reconnectTimer) {
        clearTimeout(slot.reconnectTimer);
        slot.reconnectTimer = null;
      }
      slot.reconnectAttempts = 0;
      const ws = slot.ws;
      slot.ws = null;
      slot.state = 'disconnected';
      slot.lastError = null;
      if (ws) {
        try {
          ws.onopen = null;
          ws.onmessage = null;
          ws.onerror = null;
          ws.onclose = null;
          ws.close();
        } catch {}
      }
    }
    this._emitStatus();
  }

  _subId(topicTag) {
    return `aft-${String(topicTag).slice(0, 12)}`;
  }

  subscribe(topicTag, since = null) {
    const key = String(topicTag);
    this._subscriptions.set(key, since);
    const frame = makeSubscribeFrame(this._subId(key), key, since);
    for (const slot of this._slots.values()) {
      if (slot.state === 'connected' && slot.ws) {
        this._sendRaw(slot, frame);
      }
    }
  }

  unsubscribe(topicTag) {
    const key = String(topicTag);
    if (!this._subscriptions.has(key)) return;
    this._subscriptions.delete(key);
    const frame = makeCloseFrame(this._subId(key));
    for (const slot of this._slots.values()) {
      if (slot.state === 'connected' && slot.ws) {
        this._sendRaw(slot, frame);
      }
    }
  }

  publish(topicTag, content, ephemeral = true) {
    return this._publish({
      secretKey32: this._ephemeralSecret, kind: ephemeral ? 20000 : 30078, topicTag, content,
    });
  }

  /**
   * Publishes an event that relays store. Resolves to whether a relay said that it took it
   * (NIP-01, `["OK", <event id>, true, ...]`).
   */
  publishConfirmed(topicTag, content) {
    const { id, slots } = this._publish({ secretKey32: this._ephemeralSecret, kind: 30078, topicTag, content });
    if (slots.length === 0) return Promise.resolve(false);
    return new Promise((resolve) => {
      const settle = (accepted) => {
        clearTimeout(timer);
        this._confirmations.delete(id);
        resolve(accepted);
      };
      const timer = setTimeout(() => settle(false), CONFIRMATION_TIMEOUT_MS);
      timer.unref?.();
      this._confirmations.set(id, { slots: new Set(slots), settle });
    });
  }

  /** The event fails once no relay is left that could still take it. */
  _refuse(id, slot) {
    const waiting = this._confirmations.get(id);
    if (waiting?.slots.delete(slot) && waiting.slots.size === 0) waiting.settle(false);
  }

  /** Publishes content that relays store and that replaces what `secretKey32` published there before. */
  publishReplacing(topicTag, content, secretKey32) {
    return this._publish({ secretKey32, kind: 30078, topicTag, content, dTag: topicTag });
  }

  _publish(fields) {
    const built = buildSignedNostrEvent(fields);
    this._recordSeen(built.id);
    const slots = [];
    for (const slot of this._slots.values()) {
      if (slot.state === 'connected' && slot.ws) {
        if (this._sendRaw(slot, built.frame)) {
          slot.eventsPublished++;
          slots.push(slot);
        }
      }
    }
    if (slots.length > 0) this._emitStatus();
    return { id: built.id, sentCount: slots.length, slots, event: built.event };
  }

  connectedRelayCount() {
    let count = 0;
    for (const slot of this._slots.values()) {
      if (slot.state === 'connected') count++;
    }
    return count;
  }

  relayStatuses() {
    return this.relays.map((url) => {
      const slot = this._slots.get(url);
      if (!slot) {
        return {
          url,
          state: 'disconnected',
          lastError: null,
          lastConnectedAt: null,
          eventsReceived: 0,
          eventsPublished: 0,
        };
      }
      return {
        url: slot.url,
        state: slot.state,
        lastError: slot.lastError,
        lastConnectedAt: slot.lastConnectedAt,
        eventsReceived: slot.eventsReceived,
        eventsPublished: slot.eventsPublished,
      };
    });
  }

  _connectSlot(slot) {
    if (!this.running || this.disabled || !this._WebSocket) return;
    if (slot.reconnectTimer) {
      clearTimeout(slot.reconnectTimer);
      slot.reconnectTimer = null;
    }
    slot.state = 'connecting';
    slot.lastError = null;

    let ws;
    try {
      ws = new this._WebSocket(slot.url);
    } catch (err) {
      slot.state = 'failed';
      slot.lastError = String(err?.message || err);
      this._scheduleReconnect(slot);
      this._emitStatus();
      return;
    }
    slot.ws = ws;

    ws.onopen = () => {
      if (!this.running || slot.ws !== ws) {
        try { ws.close(); } catch {}
        return;
      }
      slot.state = 'connected';
      slot.lastError = null;
      slot.lastConnectedAt = Date.now();
      slot.reconnectAttempts = 0;
      slot.closed = new Map();
      for (const [topic, since] of this._subscriptions.entries()) {
        this._sendRaw(slot, makeSubscribeFrame(this._subId(topic), topic, since));
      }
      this._emitStatus();
    };

    ws.onmessage = (ev) => {
      if (!this.running || slot.ws !== ws) return;
      const text = typeof ev?.data === 'string' ? ev.data : '';
      if (!text || text.length > MAX_MESSAGE_CHARS) return;
      if (this._confirmations.size > 0) {
        const answer = parseNostrOKFrame(text);
        if (answer?.accepted) this._confirmations.get(answer.id)?.settle(true);
        else if (answer) this._refuse(answer.id, slot);
      }
      const closed = parseNostrClosedFrame(text);
      if (closed) {
        this._subscriptionEnded(slot, ws, closed);
        return;
      }
      const parsed = parseNostrEventFrame(text);
      if (!parsed) return;
      slot.eventsReceived++;
      if (this._seenIds.has(parsed.id)) return;
      // Remember an id only for an event that really has it: a relay could otherwise suppress a
      // real event by sending garbage under its id first (NIP-01).
      const { event, ...fields } = parsed;
      if (!verifyNostrEvent(event)) return;
      this._recordSeen(parsed.id);
      try {
        this.onEvent?.({ ...fields, relayUrl: slot.url });
      } catch {}
    };

    ws.onerror = () => {
      if (slot.ws !== ws) return;
      slot.lastError = 'WebSocket connection error';
      if (slot.state !== 'connected') {
        slot.state = 'failed';
        this._emitStatus();
      }
    };

    ws.onclose = () => {
      if (slot.ws !== ws) return;
      slot.ws = null;
      for (const id of Array.from(this._confirmations.keys())) this._refuse(id, slot);
      if (!this.running) {
        slot.state = 'disconnected';
        this._emitStatus();
        return;
      }
      slot.state = slot.lastError ? 'failed' : 'disconnected';
      this._emitStatus();
      this._scheduleReconnect(slot);
    };
  }

  /**
   * A relay may end a subscription when it has too many, or for a while. Without a new one, messages on the topic
   * would no longer arrive through it although it stays connected.
   */
  _subscriptionEnded(slot, ws, { subId, reason }) {
    const topic = Array.from(this._subscriptions.keys()).find((key) => this._subId(key) === subId);
    if (topic === undefined) return;
    const ended = slot.closed.get(topic) ?? { count: 0, isWaiting: false };
    if (ended.isWaiting) return;
    console.warn(`Nostr relay ${slot.url} ended a subscription: ${reason.slice(0, 200)}`);
    slot.closed.set(topic, ended);
    ended.isWaiting = true;
    const pause = this._resubscribePauseMs * 2 ** Math.min(ended.count++, 4);
    setTimeout(() => {
      ended.isWaiting = false;
      // A new connection has subscribed to everything.
      if (!this.running || slot.ws !== ws || !this._subscriptions.has(topic)) return;
      this._sendRaw(slot, makeSubscribeFrame(subId, topic, this._subscriptions.get(topic)));
    }, pause).unref?.();
  }

  _scheduleReconnect(slot) {
    if (!this.running || this.disabled || slot.reconnectTimer) return;
    const delay = Math.min(
      RECONNECT_MAX_MS,
      RECONNECT_BASE_MS * Math.pow(2, Math.min(slot.reconnectAttempts, 4)),
    );
    slot.reconnectAttempts++;
    slot.reconnectTimer = setTimeout(() => {
      slot.reconnectTimer = null;
      if (this.running && !slot.ws) {
        this._connectSlot(slot);
      }
    }, delay);
    slot.reconnectTimer.unref?.();
  }

  _sendRaw(slot, text) {
    try {
      if (slot.ws && (slot.ws.readyState === undefined || slot.ws.readyState === 1)) {
        slot.ws.send(text);
        return true;
      }
    } catch {}
    return false;
  }

  _recordSeen(id) {
    if (this._seenIds.has(id)) return false;
    this._seenIds.add(id);
    this._seenOrder.push(id);
    if (this._seenOrder.length > MAX_SEEN_IDS) {
      const evicted = this._seenOrder.shift();
      this._seenIds.delete(evicted);
    }
    return true;
  }

  _emitStatus() {
    try {
      this.onStatusChange?.(this.relayStatuses());
    } catch {}
  }
}
