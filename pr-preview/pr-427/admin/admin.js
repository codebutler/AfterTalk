// admin.js
// Browser Admin GUI entrypoint:
// - Single-box pairing (`Admin Key or Link:` + `Connect`) accepting self-contained
//   `aftadmin1...`, `aftertalk://admin/...`, or `#key=...` hash links
// - Collapsed-by-default `Direct LAN Connection (Advanced)` disclosure for air-gapped
//   `wss://` WebSocket + TLS SHA-256 pinning
// - Persistent Ed25519 browser identity & saved remote hosts in IndexedDB

import {
  loadOrCreateBrowserIdentity,
  loadSavedHosts,
  saveRemoteHost,
  deleteRemoteHost,
  parseAdminPairingKey,
  fingerprintForPubKey,
} from './admin-crypto.mjs';
import { BrowserAdminTransport } from './admin-webrtc.mjs';

const els = {
  windowTitle: document.getElementById('window-title'),
  remoteHeaderBar: document.getElementById('remote-header-bar'),
  remoteHeaderText: document.getElementById('remote-header-text'),
  btnSignOut: document.getElementById('btn-sign-out'),
  connectGroup: document.getElementById('connect-group'),
  adminKeyInput: document.getElementById('admin-key-input'),
  btnConnectKey: document.getElementById('btn-connect-key'),
  advancedLanDetails: document.getElementById('advanced-lan-details'),
  lanWsInput: document.getElementById('lan-ws-input'),
  lanFpInput: document.getElementById('lan-fp-input'),
  lanTokenInput: document.getElementById('lan-token-input'),
  btnConnectLan: document.getElementById('btn-connect-lan'),
  connectError: document.getElementById('connect-error'),
  savedHostsGroup: document.getElementById('saved-hosts-group'),
  savedTbody: document.getElementById('saved-hosts-tbody'),
  connectedPanel: document.getElementById('connected-panel'),
  connectedSummary: document.getElementById('connected-summary'),
  capsGrid: document.getElementById('caps-grid'),
  btnLaunchWasm: document.getElementById('btn-launch-wasm'),
  identitySummary: document.getElementById('browser-identity-summary'),
  btnCopyPeer: document.getElementById('btn-copy-peer'),
};

let browserIdentity = null;
let savedHosts = [];
let activeHost = null;
let activeTransport = null;

function setError(msg) {
  els.connectError.textContent = msg || '';
}

function renderSavedHosts() {
  els.savedTbody.innerHTML = '';
  if (savedHosts.length === 0) {
    els.savedHostsGroup.classList.add('hidden');
    return;
  }
  els.savedHostsGroup.classList.remove('hidden');

  for (const host of savedHosts) {
    const tr = document.createElement('tr');
    const isActive = Boolean(activeHost && activeHost.id === host.id);

    const tdName = document.createElement('td');
    tdName.textContent = isActive ? `${host.hostName} (Active)` : host.hostName;
    const tdTx = document.createElement('td');
    tdTx.textContent = host.transportLabel || 'P2P Direct';
    const tdRole = document.createElement('td');
    tdRole.textContent = host.role === 'read_only' ? 'Read-Only' : 'Admin';

    const tdActions = document.createElement('td');
    tdActions.className = 'actions';

    const btnConn = document.createElement('button');
    btnConn.type = 'button';
    btnConn.className = 'platinum-btn small';
    btnConn.textContent = isActive ? 'Connected' : 'Connect';
    btnConn.disabled = isActive;
    btnConn.addEventListener('click', () => attachToHost(host));

    const btnRem = document.createElement('button');
    btnRem.type = 'button';
    btnRem.className = 'platinum-btn small';
    btnRem.style.marginLeft = '6px';
    btnRem.textContent = 'Remove';
    btnRem.addEventListener('click', async () => {
      if (activeHost && activeHost.id === host.id) signOut();
      await deleteRemoteHost(host.id);
      savedHosts = await loadSavedHosts();
      renderSavedHosts();
    });

    tdActions.appendChild(btnConn);
    tdActions.appendChild(btnRem);
    tr.appendChild(tdName);
    tr.appendChild(tdTx);
    tr.appendChild(tdRole);
    tr.appendChild(tdActions);
    els.savedTbody.appendChild(tr);
  }
}

function renderConnectedState(host, capabilities) {
  activeHost = host;
  els.windowTitle.textContent = `AfterTalk — ${host.hostName}`;
  const roleLabel = host.role === 'read_only' ? 'Read-Only' : 'Admin';
  els.remoteHeaderText.textContent = `Remote Host: ${host.hostName} (${host.transportLabel}, ${roleLabel})`;
  els.remoteHeaderBar.classList.add('visible');
  els.connectGroup.classList.add('hidden');
  els.connectedPanel.classList.remove('hidden');

  els.connectedSummary.textContent = host.lanWsURL
    ? `Connected over LAN WebSocket (${host.lanWsURL}) using the CBOR control plane + binary tunnels.`
    : 'Connected over WebRTC "admin" DataChannel (CBOR control plane + binary tunnels).';

  const caps = capabilities || {
    supportsNetBoot: true,
    supportsMCPTunnel: true,
    supportsAirPrint: true,
    supportsFUSE: true,
    supportsEtherTalk: true,
    supportsP2P: true,
  };
  const capRows = [
    ['EtherTalk', caps.supportsEtherTalk],
    ['NetBoot Server', caps.supportsNetBoot],
    ['MCP Tunneling', caps.supportsMCPTunnel],
    ['AirPrint Bridge', caps.supportsAirPrint],
    ['Linux FUSE Mounts', caps.supportsFUSE],
    ['P2P Trusted Peers', caps.supportsP2P],
  ];
  els.capsGrid.innerHTML = '';
  for (const [label, enabled] of capRows) {
    const div = document.createElement('div');
    div.textContent = `${enabled ? '[x]' : '[ ]'} ${label}`;
    els.capsGrid.appendChild(div);
  }
  renderSavedHosts();
}

function signOut() {
  if (activeTransport) {
    activeTransport.close();
    activeTransport = null;
  }
  activeHost = null;
  els.windowTitle.textContent = 'AfterTalk';
  els.remoteHeaderBar.classList.remove('visible');
  els.connectGroup.classList.remove('hidden');
  els.connectedPanel.classList.add('hidden');
  renderSavedHosts();
}

async function attachToHost(host) {
  setError('');
  if (activeTransport) activeTransport.close();

  const transport = new BrowserAdminTransport({
    onStateChange: (st) => {
      if (st === 'disconnected' && activeHost) {
        els.remoteHeaderText.textContent = `Reconnecting to ${activeHost.hostName}...`;
      }
    },
  });
  activeTransport = transport;

  if (host.lanWsURL) {
    try {
      await transport.connectWebSocket(host.lanWsURL);
    } catch (err) {
      setError(err.message);
      return;
    }
  } else if (typeof RTCPeerConnection !== 'undefined') {
    await transport.createWebRTCOffer();
  }

  host.lastConnectedAt = new Date().toISOString();
  await saveRemoteHost(host);
  savedHosts = await loadSavedHosts();
  renderConnectedState(host);
}

async function handleConnectWithKey() {
  setError('');
  try {
    const parsed = parseAdminPairingKey(els.adminKeyInput.value);
    const hostName = parsed.hostNameHint || 'Remote Host';
    const fp = await fingerprintForPubKey(parsed.daemonPubKey);

    const hostRecord = {
      id: parsed.daemonPeerID,
      hostName,
      daemonPeerID: parsed.daemonPeerID,
      daemonPeerCode: parsed.daemonPeerCode,
      fingerprint: fp,
      role: 'admin',
      transportLabel: parsed.lanWsHint ? 'LAN WSS' : 'P2P Direct',
      lanWsURL: parsed.lanWsHint || null,
      lastConnectedAt: new Date().toISOString(),
    };
    await attachToHost(hostRecord);
    els.adminKeyInput.value = '';
  } catch (err) {
    setError(err.message || String(err));
  }
}

async function handleConnectViaLAN() {
  setError('');
  const wsURL = els.lanWsInput.value.trim();
  if (!wsURL) {
    setError('Enter a direct LAN WebSocket URL (for example wss://192.168.1.50:8749/ws).');
    return;
  }
  let parsedURL;
  try {
    parsedURL = new URL(wsURL);
  } catch {
    setError('Invalid WebSocket URL (expected ws:// or wss://).');
    return;
  }
  if (parsedURL.protocol !== 'ws:' && parsedURL.protocol !== 'wss:') {
    setError('Direct LAN URL must start with ws:// or wss://.');
    return;
  }

  let hostName = parsedURL.hostname;
  let daemonPeerID = `lan-${parsedURL.host}`;
  let daemonPeerCode = '';
  let fp = els.lanFpInput.value.trim() || 'LAN';

  const token = els.lanTokenInput.value.trim();
  if (token) {
    try {
      const parsed = parseAdminPairingKey(token);
      hostName = parsed.hostNameHint || hostName;
      daemonPeerID = parsed.daemonPeerID;
      daemonPeerCode = parsed.daemonPeerCode;
      fp = await fingerprintForPubKey(parsed.daemonPubKey);
    } catch (err) {
      setError(err.message || String(err));
      return;
    }
  }

  await attachToHost({
    id: daemonPeerID,
    hostName,
    daemonPeerID,
    daemonPeerCode,
    fingerprint: fp,
    role: 'admin',
    transportLabel: 'LAN WSS',
    lanWsURL: wsURL,
    lastConnectedAt: new Date().toISOString(),
  });
}

function applyHashPrefill() {
  // Support hash-only deep link pre-fill (`#key=aftadmin1...` or `#aftertalk://admin/...`)
  // so secrets never appear in HTTP server logs.
  const rawHash = window.location.hash.replace(/^#/, '');
  if (!rawHash) return;
  if (rawHash.toLowerCase().startsWith('aftertalk://admin/')) {
    els.adminKeyInput.value = decodeURIComponent(rawHash);
  } else {
    const hashParams = new URLSearchParams(rawHash);
    const hashKey = hashParams.get('key');
    if (hashKey) els.adminKeyInput.value = hashKey;
  }
}

async function init() {
  browserIdentity = await loadOrCreateBrowserIdentity();
  els.identitySummary.textContent = `Browser Key: ${browserIdentity.fingerprint} (stored locally in IndexedDB)`;

  savedHosts = await loadSavedHosts();
  renderSavedHosts();

  applyHashPrefill();
  window.addEventListener('hashchange', applyHashPrefill);

  els.btnCopyPeer.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(browserIdentity.peerCode);
      els.btnCopyPeer.textContent = 'Copied!';
      setTimeout(() => { els.btnCopyPeer.textContent = 'Copy Peer Code'; }, 1500);
    } catch {}
  });
  els.btnConnectKey.addEventListener('click', handleConnectWithKey);
  els.adminKeyInput.addEventListener('keydown', (e) => {
    if (e.key === 'Enter') handleConnectWithKey();
  });
  els.btnConnectLan.addEventListener('click', handleConnectViaLAN);
  els.btnSignOut.addEventListener('click', signOut);
  els.btnLaunchWasm.addEventListener('click', () => {
    if (!activeHost) return;
    const params = new URLSearchParams({
      remote_peer: activeHost.daemonPeerCode || activeHost.daemonPeerID,
      remote_name: activeHost.hostName,
    });
    window.location.href = `../demo/?${params.toString()}`;
  });

  window.__AFTERTALK_ADMIN_READY__ = {
    peerCode: browserIdentity.peerCode,
    fingerprint: browserIdentity.fingerprint,
  };
}

init().catch((err) => setError(err.message || String(err)));
