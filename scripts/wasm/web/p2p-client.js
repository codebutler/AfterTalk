// p2p-client.js
// Static browser client pairing `trystero/nostr` with `AfterTalkEmbed.wasm`.
// Uses the exact same Trystero Nostr topics (`aftertalk.directory.v1`, `aftertalk.inbox.v1`,
// `aftertalk.pair.v1`), presence cards, and WebRTC DataChannels (`ddp` + `ctrl`)
// as the native AfterTalk Swift implementation.
//
// This is a small sample. It does not sign or verify presence cards and trust messages, so names
// and requests shown here are unproven. The Web Demo (`scripts/wasm/demo/p2p-*.mjs`) implements
// the protocol of docs/P2P_PROTOCOL.md.

import { joinRoom } from 'https://esm.sh/trystero@0.20.1/nostr';

const APP_ID = 'aftertalk.v1';
const DIRECTORY_ROOM = 'aftertalk.directory.v1';
const STORAGE_KEY = 'aftertalk.web.p2p.v1';

const logEl = document.getElementById('event-log');
const fpEl = document.getElementById('fingerprint');
const relayEl = document.getElementById('relay-status');
const visSelect = document.getElementById('visibility-select');
const trustedBody = document.getElementById('trusted-body');
const reqList = document.getElementById('requests-list');
const dirBody = document.getElementById('directory-body');
const reqCountEl = document.getElementById('req-count');
const dirCountEl = document.getElementById('dir-count');

const state = {
  peerID: '',
  fingerprint: '',
  displayName: 'AfterTalk Web',
  zoneName: 'Web',
  visibility: 'unlisted',
  trusted: [],
  requests: [],
  directory: new Map(),
  pairRooms: new Map(),
};

/** Peers asked for trust since the page was opened. */
const sentRequests = new Set();

function log(msg) {
  const ts = new Date().toLocaleTimeString();
  logEl.textContent = `[${ts}] ${msg}\n` + logEl.textContent.slice(0, 4000);
}

async function sha256Hex(str) {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(str));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

async function initIdentity() {
  const saved = JSON.parse(localStorage.getItem(STORAGE_KEY) || 'null');
  if (saved && saved.peerID) {
    state.peerID = saved.peerID;
    state.trusted = saved.trusted || [];
    state.visibility = saved.visibility || 'unlisted';
  } else {
    const bytes = crypto.getRandomValues(new Uint8Array(32));
    state.peerID = [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
    saveState();
  }
  const h = await sha256Hex(state.peerID);
  state.fingerprint = `${h.slice(0, 4).toUpperCase()}-${h.slice(4, 8).toUpperCase()}`;
  fpEl.textContent = state.fingerprint;
  visSelect.value = state.visibility;
}

function saveState() {
  localStorage.setItem(STORAGE_KEY, JSON.stringify({
    peerID: state.peerID,
    trusted: state.trusted,
    visibility: state.visibility,
  }));
}

async function pairwiseTopic(peerA, peerB) {
  const [lo, hi] = [peerA.toLowerCase(), peerB.toLowerCase()].sort();
  return sha256Hex(`aftertalk.pair.v1:${lo}:${hi}`);
}

function renderUI() {
  reqCountEl.textContent = state.requests.length > 0 ? `(${state.requests.length})` : '';
  dirCountEl.textContent = state.directory.size > 0 ? `(${state.directory.size})` : '';

  if (state.trusted.length === 0) {
    trustedBody.innerHTML = '<tr><td colspan="4" class="muted">No trusted peers yet.</td></tr>';
  } else {
    trustedBody.innerHTML = state.trusted.map((p) => `
      <tr>
        <td>${escapeHTML(p.displayName)}</td>
        <td>${escapeHTML(p.zoneName || '—')}</td>
        <td>${p.connected ? 'Connected · WebRTC' : 'Offline'}</td>
        <td><button data-revoke="${escapeHTML(p.peerID)}">Remove</button></td>
      </tr>
    `).join('');
  }

  if (state.requests.length === 0) {
    reqList.innerHTML = '<div class="muted">No pending trust requests.</div>';
  } else {
    reqList.innerHTML = state.requests.map((r) => `
      <div class="request-card">
        <strong>${escapeHTML(r.displayName)}</strong> (${escapeHTML(r.fingerprint)})
        <div class="muted">${escapeHTML(r.note || '')}</div>
        <div class="btn-row">
          <button class="default-btn" data-approve="${escapeHTML(r.peerID)}">Approve</button>
          <button data-ignore="${escapeHTML(r.peerID)}">Ignore</button>
        </div>
      </div>
    `).join('');
  }

  const cards = [...state.directory.values()];
  if (cards.length === 0) {
    dirBody.innerHTML = '<tr><td colspan="4" class="muted">Listening on aftertalk.directory.v1...</td></tr>';
  } else {
    dirBody.innerHTML = cards.map((c) => `
      <tr>
        <td>${escapeHTML(c.displayName)}</td>
        <td>${escapeHTML(c.zoneName || '—')}</td>
        <td>${c.accessMode === 'public' ? 'Public' : 'Approval'}</td>
        <td><button data-dir-connect="${escapeHTML(c.peerID)}">${c.accessMode === 'public' ? 'Connect' : 'Request'}</button></td>
      </tr>
    `).join('');
  }
}

/** A peer ID as this client creates them: 32 bytes in lowercase hex. */
function isPeerID(value) {
  return typeof value === 'string' && /^[0-9a-f]{64}$/.test(value);
}

function escapeHTML(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

async function openPairwiseChannel(peer) {
  if (state.pairRooms.has(peer.peerID)) return;
  const topic = await pairwiseTopic(state.peerID, peer.peerID);
  const room = joinRoom({ appId: APP_ID }, topic);
  const [sendDDP, onDDP] = room.makeAction('ddp');
  const [sendCtrl, onCtrl] = room.makeAction('ctrl');

  room.onPeerJoin((webrtcPeerID) => {
    peer.connected = true;
    log(`WebRTC DataChannel connected to ${peer.displayName} (${webrtcPeerID})`);
    sendCtrl({ type: 'hello', peerID: state.peerID, displayName: state.displayName, zoneName: state.zoneName });
    renderUI();
  });

  room.onPeerLeave(() => {
    peer.connected = false;
    log(`Disconnected from ${peer.displayName}`);
    renderUI();
  });

  onDDP((bytes) => {
    // Forward raw DDP datagram directly into AfterTalkEmbed.wasm station when loaded
    if (window.afterTalkWasmStation && typeof window.afterTalkWasmStation.deliverDDP === 'function') {
      window.afterTalkWasmStation.deliverDDP(new Uint8Array(bytes));
    }
  });

  onCtrl((msg) => {
    log(`Control from ${peer.displayName}: ${JSON.stringify(msg)}`);
  });

  state.pairRooms.set(peer.peerID, { room, sendDDP, sendCtrl });
}

async function main() {
  await initIdentity();
  renderUI();

  const dirRoom = joinRoom({ appId: APP_ID }, DIRECTORY_ROOM);
  const [sendCard, onCard] = dirRoom.makeAction('dir-card');
  const [sendTrust, onTrust] = dirRoom.makeAction('trust-msg');
  relayEl.textContent = 'Relays: Trystero Nostr';

  const publishPresence = () => {
    if (state.visibility === 'unlisted') return;
    sendCard({
      peerID: state.peerID,
      displayName: state.displayName,
      zoneName: state.zoneName,
      accessMode: state.visibility === 'public' ? 'public' : 'approval',
      timestamp: Math.floor(Date.now() / 1000),
    });
  };

  onCard((card) => {
    if (!isPeerID(card?.peerID) || card.peerID === state.peerID) return;
    state.directory.set(card.peerID, card);
    renderUI();
  });

  onTrust((msg) => {
    if (msg?.toPeerID !== state.peerID || !isPeerID(msg.fromPeerID)) return;
    if (msg.kind === 'trust_request') {
      if (!state.requests.some((r) => r.peerID === msg.fromPeerID)) {
        state.requests.unshift({
          peerID: msg.fromPeerID,
          displayName: msg.displayName || msg.fromPeerID.slice(0, 8),
          zoneName: msg.zoneName || '',
          fingerprint: msg.fromPeerID.slice(0, 8).toUpperCase(),
          note: msg.note || '',
        });
        log(`Incoming trust request from ${msg.displayName}`);
        renderUI();
      }
    } else if (msg.kind === 'trust_accepted') {
      // Only an answer to our own request makes somebody trusted.
      if (sentRequests.delete(msg.fromPeerID) && !state.trusted.some((p) => p.peerID === msg.fromPeerID)) {
        const peer = { peerID: msg.fromPeerID, displayName: msg.displayName, zoneName: msg.zoneName, connected: false };
        state.trusted.unshift(peer);
        saveState();
        openPairwiseChannel(peer);
        log(`${msg.displayName} approved your request!`);
        renderUI();
      }
    }
  });

  for (const peer of state.trusted) {
    openPairwiseChannel(peer);
  }
  setInterval(publishPresence, 15000);
  publishPresence();

  // Tabs
  document.querySelectorAll('.tab').forEach((btn) => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('.tab').forEach((b) => b.classList.remove('active'));
      document.querySelectorAll('.tab-panel').forEach((p) => p.classList.remove('active'));
      btn.classList.add('active');
      document.getElementById(`tab-${btn.dataset.tab}`).classList.add('active');
    });
  });

  visSelect.addEventListener('change', () => {
    state.visibility = visSelect.value;
    saveState();
    publishPresence();
    log(`Visibility set to ${state.visibility}`);
  });

  document.getElementById('copy-code-btn').addEventListener('click', () => {
    navigator.clipboard?.writeText(state.peerID);
    log(`Copied peer ID (${state.fingerprint}) to clipboard.`);
  });

  document.getElementById('add-peer-btn').addEventListener('click', () => {
    const raw = document.getElementById('peer-code-input').value.trim();
    if (!raw) return;
    sentRequests.add(raw);
    sendTrust({
      kind: 'trust_request',
      toPeerID: raw,
      fromPeerID: state.peerID,
      displayName: state.displayName,
      zoneName: state.zoneName,
      note: 'Hello from AfterTalk Web!',
    });
    document.getElementById('peer-code-input').value = '';
    log(`Sent trust request to ${raw.slice(0, 16)}...`);
  });

  document.body.addEventListener('click', (e) => {
    const approve = e.target.dataset.approve;
    if (approve) {
      const idx = state.requests.findIndex((r) => r.peerID === approve);
      if (idx >= 0) {
        const [req] = state.requests.splice(idx, 1);
        const peer = { peerID: req.peerID, displayName: req.displayName, zoneName: req.zoneName, connected: false };
        state.trusted.unshift(peer);
        saveState();
        sendTrust({ kind: 'trust_accepted', toPeerID: req.peerID, fromPeerID: state.peerID, displayName: state.displayName, zoneName: state.zoneName });
        openPairwiseChannel(peer);
        renderUI();
      }
    }
    const revoke = e.target.dataset.revoke;
    if (revoke) {
      state.trusted = state.trusted.filter((p) => p.peerID !== revoke);
      const pair = state.pairRooms.get(revoke);
      if (pair) { pair.room.leave(); state.pairRooms.delete(revoke); }
      saveState();
      renderUI();
    }
    const dirTarget = e.target.dataset.dirConnect;
    if (dirTarget) {
      const card = state.directory.get(dirTarget);
      if (card) {
        if (card.accessMode === 'public') {
          openPairwiseChannel({ peerID: card.peerID, displayName: card.displayName, zoneName: card.zoneName, connected: false });
        } else {
          sentRequests.add(card.peerID);
          sendTrust({ kind: 'trust_request', toPeerID: card.peerID, fromPeerID: state.peerID, displayName: state.displayName, zoneName: state.zoneName });
          log(`Sent trust request to ${card.displayName}.`);
        }
      }
    }
  });
}

main();
