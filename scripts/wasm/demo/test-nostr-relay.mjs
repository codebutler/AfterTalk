// test-nostr-relay.mjs
// Zero-dependency RFC 6455 WebSocket Nostr relay (NIP-01) for offline E2E &
// Browser <-> Native Swift WebRTC DataChannel interop testing.
//
// Supports:
//   - `["EVENT", <event>]` -> replies `["OK", id, true, ""]`, stores replaceable/
//     parameterized-replaceable events (kind 30078 / 30000..39999) and normal events
//     (kind < 20000), broadcasts all matching events (including ephemeral kind 20000..29999)
//     to active `REQ` subscriptions.
//   - `["REQ", subId, filter1, ...]` -> replays matching stored events, then emits `["EOSE", subId]`.
//   - `["CLOSE", subId]` -> removes subscription.
//   - Full RFC 6455 framing (client-masked 7-bit, 16-bit, and 64-bit payload lengths,
//     fragmented frames, ping/pong, close handshake).

import crypto from 'node:crypto';
import http from 'node:http';

const WS_MAGIC = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

function encodeWsFrame(opcode, payloadBuf) {
  const payload = Buffer.isBuffer(payloadBuf) ? payloadBuf : Buffer.from(payloadBuf);
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.alloc(2);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payload]);
}

function matchesFilter(event, filter) {
  if (!filter || typeof filter !== 'object') return true;
  if (Array.isArray(filter.ids) && !filter.ids.includes(event.id)) return false;
  if (Array.isArray(filter.authors) && !filter.authors.includes(event.pubkey)) return false;
  if (Array.isArray(filter.kinds) && !filter.kinds.includes(event.kind)) return false;
  if (typeof filter.since === 'number' && event.created_at < filter.since) return false;
  if (typeof filter.until === 'number' && event.created_at > filter.until) return false;

  for (const [k, vals] of Object.entries(filter)) {
    if (!k.startsWith('#') || k.length !== 2 || !Array.isArray(vals)) continue;
    const tagName = k.slice(1);
    const eventTagValues = (event.tags || [])
      .filter((t) => Array.isArray(t) && t[0] === tagName && typeof t[1] === 'string')
      .map((t) => t[1]);
    if (!vals.some((v) => eventTagValues.includes(v))) {
      return false;
    }
  }
  return true;
}

function matchesAnyFilter(event, filters) {
  if (!Array.isArray(filters) || filters.length === 0) return true;
  return filters.some((f) => matchesFilter(event, f));
}

export async function startLocalNostrRelay(options = {}) {
  const host = options.host || '127.0.0.1';
  const port = options.port ?? 0;
  const onEventHook = options.onEvent || null;

  /** @type {Set<object>} */
  const clients = new Set();
  /** @type {Array<object>} */
  const storedEvents = [];
  /** @type {Array<object>} */
  const eventLog = [];

  function sendJson(client, obj) {
    if (client.closed) return;
    try {
      client.socket.write(encodeWsFrame(0x1, Buffer.from(JSON.stringify(obj), 'utf8')));
    } catch {
      client.closed = true;
    }
  }

  function handleClientMessage(client, text) {
    let arr;
    try {
      arr = JSON.parse(text);
    } catch {
      return;
    }
    if (!Array.isArray(arr) || arr.length < 2) return;
    const type = arr[0];

    if (type === 'REQ') {
      const subId = String(arr[1]);
      const filters = arr.slice(2);
      client.subs.set(subId, filters);
      for (const ev of storedEvents) {
        if (matchesAnyFilter(ev, filters)) {
          sendJson(client, ['EVENT', subId, ev]);
        }
      }
      sendJson(client, ['EOSE', subId]);
    } else if (type === 'CLOSE') {
      client.subs.delete(String(arr[1]));
    } else if (type === 'EVENT') {
      const ev = arr[1];
      if (!ev || typeof ev !== 'object' || typeof ev.id !== 'string') return;
      eventLog.push({ receivedAt: Date.now(), event: ev });
      if (onEventHook) {
        try { onEventHook(ev); } catch {}
      }

      // Store non-ephemeral events (NIP-01: 20000..29999 are ephemeral;
      // 30000..39999 are parameterized replaceable by (pubkey, kind, d-tag)).
      const kind = Number(ev.kind);
      if (!(kind >= 20000 && kind < 30000)) {
        if (kind >= 30000 && kind < 40000) {
          const dTag = (ev.tags || []).find((t) => Array.isArray(t) && t[0] === 'd')?.[1] ?? '';
          for (let i = storedEvents.length - 1; i >= 0; i--) {
            const old = storedEvents[i];
            const oldD = (old.tags || []).find((t) => Array.isArray(t) && t[0] === 'd')?.[1] ?? '';
            if (old.pubkey === ev.pubkey && old.kind === ev.kind && oldD === dTag) {
              storedEvents.splice(i, 1);
            }
          }
        }
        storedEvents.push(ev);
      }

      sendJson(client, ['OK', ev.id, true, '']);

      // Broadcast to all subscribers (including sender's sibling subs if matching)
      for (const c of clients) {
        if (c.closed) continue;
        for (const [subId, filters] of c.subs.entries()) {
          if (matchesAnyFilter(ev, filters)) {
            sendJson(c, ['EVENT', subId, ev]);
          }
        }
      }
    }
  }

  const server = http.createServer((_req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/nostr+json' });
    res.end(JSON.stringify({ name: 'AfterTalk Local Test Relay', supported_nips: [1, 13] }));
  });

  server.on('upgrade', (req, socket) => {
    const key = req.headers['sec-websocket-key'];
    if (!key) {
      socket.destroy();
      return;
    }
    const accept = crypto.createHash('sha1').update(String(key) + WS_MAGIC).digest('base64');
    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n' +
      'Upgrade: websocket\r\n' +
      'Connection: Upgrade\r\n' +
      `Sec-WebSocket-Accept: ${accept}\r\n` +
      '\r\n'
    );

    const client = {
      socket,
      subs: new Map(),
      closed: false,
      buf: Buffer.alloc(0),
      fragOpcode: 0,
      fragChunks: [],
    };
    clients.add(client);

    socket.on('data', (chunk) => {
      client.buf = Buffer.concat([client.buf, chunk]);
      while (client.buf.length >= 2) {
        const b0 = client.buf[0];
        const b1 = client.buf[1];
        const fin = (b0 & 0x80) !== 0;
        const opcode = b0 & 0x0f;
        const masked = (b1 & 0x80) !== 0;
        let payloadLen = b1 & 0x7f;
        let offset = 2;

        if (payloadLen === 126) {
          if (client.buf.length < offset + 2) return;
          payloadLen = client.buf.readUInt16BE(offset);
          offset += 2;
        } else if (payloadLen === 127) {
          if (client.buf.length < offset + 8) return;
          payloadLen = Number(client.buf.readBigUInt64BE(offset));
          offset += 8;
        }

        const maskLen = masked ? 4 : 0;
        if (client.buf.length < offset + maskLen + payloadLen) return;

        let maskKey = null;
        if (masked) {
          maskKey = client.buf.subarray(offset, offset + 4);
          offset += 4;
        }
        const payload = Buffer.from(client.buf.subarray(offset, offset + payloadLen));
        client.buf = client.buf.subarray(offset + payloadLen);

        if (maskKey) {
          for (let i = 0; i < payload.length; i++) {
            payload[i] ^= maskKey[i & 3];
          }
        }

        if (opcode === 0x8) {
          // Close
          client.closed = true;
          try { socket.write(encodeWsFrame(0x8, Buffer.alloc(0))); } catch {}
          socket.end();
          return;
        }
        if (opcode === 0x9) {
          // Ping -> Pong
          try { socket.write(encodeWsFrame(0xa, payload)); } catch {}
          continue;
        }
        if (opcode === 0xa) {
          // Pong
          continue;
        }

        if (opcode !== 0x0) {
          client.fragOpcode = opcode;
          client.fragChunks = [payload];
        } else {
          client.fragChunks.push(payload);
        }

        if (fin) {
          const full = Buffer.concat(client.fragChunks);
          client.fragChunks = [];
          if (client.fragOpcode === 0x1) {
            handleClientMessage(client, full.toString('utf8'));
          }
        }
      }
    });

    const cleanup = () => {
      client.closed = true;
      clients.delete(client);
    };
    socket.on('close', cleanup);
    socket.on('error', cleanup);
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, resolve);
  });

  const boundPort = server.address().port;
  const url = `ws://${host}:${boundPort}`;

  return {
    url,
    port: boundPort,
    eventLog,
    storedEvents,
    clientCount: () => clients.size,
    async close() {
      for (const c of clients) {
        c.closed = true;
        try { c.socket.destroy(); } catch {}
      }
      clients.clear();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}
