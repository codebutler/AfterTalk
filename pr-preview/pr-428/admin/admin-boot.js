// admin-boot.js
// Thin WebAssembly host shim for `/admin/`:
// - Zero custom HTML/CSS UI replica — boots the real compiled Swift + Dear ImGui
//   Classic Mac OS 9 Platinum WebAssembly app directly onto `#aftertalk-canvas`
//   in standalone `adminMode` (no local virtual Macs booted).
// - Manages persistent Ed25519 browser identity in IndexedDB (`admin-crypto.mjs`),
//   real Nostr NIP-01 + WebRTC `"admin"` DataChannel (and optional WSS) CBOR
//   transport (`admin-webrtc.mjs`), automatic mutual-Ed25519 reload reconnect,
//   live remote folder browsing, and hash-only `#key=...` / `#aftertalk://admin/...`
//   pre-fill.
// - Shares the single compiled WASM module + assets staged in `../demo/` (with
//   automatic `./` fallback when served standalone from a single folder).

import { loadOrCreateBrowserIdentity, loadSavedHosts, saveRemoteHost } from './admin-crypto.mjs';
import { BrowserAdminTransport, DEFAULT_NOSTR_RELAYS } from './admin-webrtc.mjs';

function extractHashKey() {
  const rawHash = window.location.hash.replace(/^#/, '');
  if (!rawHash) return '';
  if (rawHash.toLowerCase().startsWith('aftertalk://admin/')) {
    return decodeURIComponent(rawHash);
  }
  const params = new URLSearchParams(rawHash);
  return params.get('key') || '';
}

function resolveConfiguredRelays() {
  if (Array.isArray(window.__AFTERTALK_NOSTR_RELAYS__) && window.__AFTERTALK_NOSTR_RELAYS__.length > 0) {
    return window.__AFTERTALK_NOSTR_RELAYS__;
  }
  const params = new URLSearchParams(window.location.search);
  const raw = params.get('relays') || '';
  if (raw.trim()) {
    const parsed = raw.split(',').map((s) => s.trim()).filter(Boolean);
    if (parsed.length > 0) return parsed;
  }
  return DEFAULT_NOSTR_RELAYS;
}

async function resolveAssetBase() {
  try {
    const res = await fetch('../demo/assets/icons-manifest.json', { method: 'HEAD' });
    if (res.ok) return '../demo';
  } catch (_) {}
  return '.';
}

function normalizeServices(rawServices) {
  if (!Array.isArray(rawServices)) return [];
  return rawServices.map((svc) => ({
    id: String(svc?.id || ''),
    kind: String(svc?.kind || ''),
    state: String(svc?.state || 'running'),
    serverName: typeof svc?.details?.server_name === 'string'
      ? svc.details.server_name
      : (typeof svc?.details?.server_name?.string === 'string' ? svc.details.server_name.string : ''),
  }));
}

async function startAdminApp() {
  const statusEl = document.getElementById('loading-status');
  const setStatus = (msg) => { if (statusEl) statusEl.textContent = msg; };

  setStatus('Loading browser admin identity (IndexedDB)...');
  const identity = await loadOrCreateBrowserIdentity();
  const assetBase = await resolveAssetBase();
  const initialAdminKey = extractHashKey();
  const nostrRelays = resolveConfiguredRelays();

  let activeTransport = null;
  let guiHandle = null;

  function disconnectTransport() {
    if (activeTransport) {
      try { activeTransport.close(); } catch {}
      activeTransport = null;
    }
    window.__AFTERTALK_ADMIN_LIVE_SESSION__ = null;
  }

  function buildLivePayload({ ack, status, transportKind, lanAddress = '' }) {
    const caps = status?.capabilities || {};
    return {
      hostName: ack.hostName || status?.host_name || 'Remote Host',
      hostID: ack.hostID || status?.host_id || 'remote-host',
      daemonPeerID: ack.daemonPeerID || '',
      role: ack.role || 'admin',
      transport: transportKind,
      lanAddress,
      platform: caps.platform || 'Linux',
      afterTalkVersion: caps.aftertalk_version || '1.0.0',
      supportsEtherTalk: caps.supports_ethertalk ?? true,
      supportsNetBoot: caps.supports_netboot ?? true,
      supportsAirPrint: caps.supports_airprint ?? true,
      supportsFUSE: caps.supports_fuse ?? true,
      supportsFSKit: caps.supports_fskit ?? false,
      supportsMCPTunnel: caps.supports_mcp_tunnel ?? true,
      supportsP2P: caps.supports_p2p ?? true,
      supportsLANFallback: caps.supports_lan_fallback ?? true,
      services: normalizeServices(status?.services),
    };
  }

  async function connectLiveP2P({ adminKey = '', daemonPeerID = '' }) {
    disconnectTransport();
    window.__AFTERTALK_ADMIN_LAST_ERROR__ = null;

    try {
      const transport = new BrowserAdminTransport({
        onClose: () => {
          if (activeTransport === transport) activeTransport = null;
        },
      });
      activeTransport = transport;

      const { ack, status } = await transport.connectAndHandshakeP2P({
        relays: nostrRelays,
        identity,
        adminKey,
        daemonPeerID,
        clientLabel: 'Browser Admin',
      });

      const livePayload = buildLivePayload({
        ack,
        status,
        transportKind: 'p2p_direct',
      });

      await saveRemoteHost({
        id: livePayload.hostID,
        hostName: livePayload.hostName,
        daemonPeerID: livePayload.daemonPeerID,
        transport: 'p2p_direct',
        role: livePayload.role,
        lastConnectedAt: new Date().toISOString(),
      });

      window.__AFTERTALK_ADMIN_LIVE_SESSION__ = {
        ...livePayload,
        serviceCount: livePayload.services.length,
        pairedFresh: Boolean(ack.pairingResult),
      };

      guiHandle?.applyAdminLiveSession(livePayload);
    } catch (err) {
      const msg = String(err?.message || err);
      window.__AFTERTALK_ADMIN_LAST_ERROR__ = msg;
      guiHandle?.setAdminError(msg);
    }
  }

  async function connectLiveLAN({ url, tlsFingerprint, adminKey }) {
    disconnectTransport();
    window.__AFTERTALK_ADMIN_LAST_ERROR__ = null;

    try {
      const saved = await loadSavedHosts();
      const matchedSaved = saved.find((h) => h.wsURL === url);
      const transport = new BrowserAdminTransport({
        onClose: () => {
          if (activeTransport === transport) activeTransport = null;
        },
      });
      activeTransport = transport;

      const { ack, status } = await transport.connectAndHandshakeWebSocket({
        wsURL: url,
        identity,
        adminKey,
        daemonPeerID: matchedSaved?.daemonPeerID || '',
        clientLabel: 'Browser Admin',
      });

      const parsedURL = new URL(url);
      const lanAddress = `${parsedURL.hostname}:${parsedURL.port || (parsedURL.protocol === 'wss:' ? 443 : 80)}`;
      const livePayload = buildLivePayload({
        ack,
        status,
        transportKind: 'lan_https',
        lanAddress,
      });

      await saveRemoteHost({
        id: livePayload.hostID,
        hostName: livePayload.hostName,
        daemonPeerID: livePayload.daemonPeerID,
        wsURL: url,
        tlsFingerprint: tlsFingerprint || '',
        transport: 'lan_https',
        role: livePayload.role,
        lastConnectedAt: new Date().toISOString(),
      });

      window.__AFTERTALK_ADMIN_LIVE_SESSION__ = {
        ...livePayload,
        serviceCount: livePayload.services.length,
        pairedFresh: Boolean(ack.pairingResult),
      };

      guiHandle?.applyAdminLiveSession(livePayload);
    } catch (err) {
      const msg = String(err?.message || err);
      window.__AFTERTALK_ADMIN_LAST_ERROR__ = msg;
      guiHandle?.setAdminError(msg);
    }
  }

  async function browseLiveHostPath(pathStr) {
    if (!activeTransport) {
      guiHandle?.applyAdminDirectoryListing({
        path: pathStr || '/',
        entries: [],
        error: 'Not connected to a remote host.',
      });
      return;
    }
    try {
      const listing = await activeTransport.browseHostPath(pathStr || null);
      if (!listing) {
        guiHandle?.applyAdminDirectoryListing({
          path: pathStr || '/',
          entries: [],
          error: 'Empty directory response from remote host.',
        });
        return;
      }
      const normalized = {
        path: listing.path || '/',
        parentPath: listing.parent_path || null,
        allowedRoots: Array.isArray(listing.allowed_roots) ? listing.allowed_roots : [],
        entries: Array.isArray(listing.entries)
          ? listing.entries.map((e) => ({
            name: String(e.name || ''),
            fullPath: String(e.full_path || ''),
            isDirectory: Boolean(e.is_directory),
            sizeBytes: Number(e.size_bytes || 0),
            isReadable: e.is_readable !== false,
            isWritable: Boolean(e.is_writable),
          }))
          : [],
      };
      window.__AFTERTALK_ADMIN_LAST_LISTING__ = normalized;
      guiHandle?.applyAdminDirectoryListing(normalized);
    } catch (err) {
      const msg = String(err?.message || err);
      guiHandle?.applyAdminDirectoryListing({
        path: pathStr || '/',
        entries: [],
        error: msg,
      });
    }
  }

  window.__AFTERTALK_ADMIN_TRANSPORT_CLASS__ = BrowserAdminTransport;
  window.__AFTERTALK_BOOT_CONFIG__ = {
    assetBase,
    wasmURL: `${assetBase}/AfterTalkGUI.wasm`,
    adminMode: true,
    initialAdminKey,
    onAdminConnectP2P(opts) {
      void connectLiveP2P(opts);
      return true;
    },
    onAdminConnectLAN(opts) {
      void connectLiveLAN(opts);
      return true;
    },
    onAdminBrowsePath(pathStr) {
      void browseLiveHostPath(pathStr);
      return true;
    },
    onAdminDisconnect() {
      disconnectTransport();
    },
    async onReady({ afterTalkGUI }) {
      guiHandle = afterTalkGUI;
      window.addEventListener('hashchange', () => {
        const nextKey = extractHashKey();
        if (nextKey) afterTalkGUI.setAdminPrefillKey(nextKey);
      });
      window.__AFTERTALK_ADMIN_READY__ = {
        peerCode: identity.peerCode,
        fingerprint: identity.fingerprint,
        assetBase,
        relays: nostrRelays,
      };

      // Automatic mutual-Ed25519 WebRTC reconnect on page reload when a previously
      // paired P2P host exists in IndexedDB and no new `#key=` invite was supplied.
      const autoReconnect = new URLSearchParams(window.location.search).get('autoconnect') !== '0';
      if (!initialAdminKey && autoReconnect) {
        try {
          const saved = await loadSavedHosts();
          const p2pHost = saved.find((h) => h.daemonPeerID && h.transport !== 'lan_https');
          if (p2pHost) {
            void connectLiveP2P({ adminKey: '', daemonPeerID: p2pHost.daemonPeerID });
          }
        } catch (_) {}
      }
    },
  };

  setStatus('Starting AfterTalk Platinum WebAssembly app...');
  await import(`${assetBase}/gui-host.js`);
}

startAdminApp().catch((err) => {
  console.error('[AfterTalk Admin Boot Error]', err);
  const titleEl = document.getElementById('loading-title');
  const statusEl = document.getElementById('loading-status');
  if (titleEl) titleEl.textContent = 'AfterTalk Failed to Start';
  if (statusEl) statusEl.textContent = String(err?.message || err);
});
