// admin-boot.js
// Thin WebAssembly host shim for `/admin/`:
// - Zero custom HTML/CSS UI replica — boots the real compiled Swift + Dear ImGui
//   Classic Mac OS 9 Platinum WebAssembly app directly onto `#aftertalk-canvas`
//   in standalone `adminMode` (no local virtual Macs booted).
// - Manages the persistent browser identity in IndexedDB (`admin-crypto.mjs`),
//   real Nostr NIP-01 + WebRTC `"admin"` DataChannel (and optional WSS) CBOR
//   transport (`admin-webrtc.mjs`), automatic reconnect on reload,
//   live remote folder browsing, and hash-only `#key=...` / `#aftertalk://admin/...`
//   pre-fill.
// - Shares the single compiled WASM module + assets staged in `../demo/` (with
//   automatic `./` fallback when served standalone from a single folder).

import { loadOrCreateBrowserIdentity, loadSavedHosts, saveRemoteHost } from './admin-crypto.mjs';
import { BrowserAdminTransport, configuredNostrRelays } from './admin-webrtc.mjs';

/** How often the page asks for the state of the services. */
const SERVICE_REFRESH_MS = 10_000;

function extractHashKey() {
  const rawHash = window.location.hash.replace(/^#/, '');
  if (!rawHash) return '';
  if (rawHash.toLowerCase().startsWith('aftertalk://admin/')) {
    return decodeURIComponent(rawHash);
  }
  const params = new URLSearchParams(rawHash);
  return params.get('key') || '';
}

/** Takes a key that was used out of the address. It works only once, so a reload must not try it again. */
function removeHashKey() {
  if (extractHashKey()) window.history.replaceState(null, '', window.location.pathname + window.location.search);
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
    error: typeof svc?.last_error === 'string' ? svc.last_error : null,
  }));
}

async function startAdminApp() {
  const statusEl = document.getElementById('loading-status');
  const setStatus = (msg) => { if (statusEl) statusEl.textContent = msg; };

  setStatus('Loading browser admin identity (IndexedDB)...');
  const identity = await loadOrCreateBrowserIdentity();
  const assetBase = await resolveAssetBase();
  const initialAdminKey = extractHashKey();
  const nostrRelays = configuredNostrRelays(window);

  /** The newest connection, also while it is being made. Only this one may change the page. */
  let activeTransport = null;
  let guiHandle = null;
  let isServiceActionRunning = false;

  function disconnectTransport() {
    const transport = activeTransport;
    activeTransport = null;
    window.__AFTERTALK_ADMIN_LIVE_SESSION__ = null;
    transport?.close();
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

  /**
   * Connects and shows the host, instead of the one before. A second attempt ends the first, whose
   * outcome no longer counts.
   *
   * @param handshake Signs in on the transport and resolves with `{ ack, status }`.
   * @param details What `buildLivePayload` and the saved host need to know about the connection.
   */
  async function connectLive(handshake, details, savedDetails = {}) {
    disconnectTransport();
    window.__AFTERTALK_ADMIN_LAST_ERROR__ = null;

    let isLive = false;
    const transport = new BrowserAdminTransport({
      onClose: () => {
        if (activeTransport !== transport || !isLive) return;
        activeTransport = null;
        window.__AFTERTALK_ADMIN_LIVE_SESSION__ = null;
        guiHandle?.adminConnectionLost();
      },
    });
    activeTransport = transport;

    try {
      const { ack, status } = await handshake(transport);
      const livePayload = buildLivePayload({ ack, status, ...details });
      await saveRemoteHost({
        id: livePayload.hostID,
        hostName: livePayload.hostName,
        daemonPeerID: livePayload.daemonPeerID,
        transport: details.transportKind,
        role: livePayload.role,
        lastConnectedAt: new Date().toISOString(),
        ...savedDetails,
      });
      if (ack.pairingResult) removeHashKey();
      if (activeTransport !== transport) return;
      if (transport.isClosed) throw new Error('The remote host closed the connection.');
      isLive = true;
      window.__AFTERTALK_ADMIN_LIVE_SESSION__ = {
        ...livePayload,
        serviceCount: livePayload.services.length,
        pairedFresh: Boolean(ack.pairingResult),
      };
      guiHandle?.applyAdminLiveSession(livePayload);
    } catch (err) {
      transport.close();
      if (activeTransport !== transport) return;
      activeTransport = null;
      const msg = String(err?.message || err);
      window.__AFTERTALK_ADMIN_LAST_ERROR__ = msg;
      guiHandle?.setAdminError(msg);
    }
  }

  function connectLiveP2P({ adminKey = '', daemonPeerID = '' }) {
    return connectLive((transport) => transport.connectAndHandshakeP2P({
      relays: nostrRelays, identity, adminKey, daemonPeerID, clientLabel: 'Browser Admin',
    }), { transportKind: 'p2p_direct' });
  }

  function connectLiveLAN({ url, tlsFingerprint, adminKey }) {
    let lanAddress = '';
    try {
      const { hostname, port, protocol } = new URL(url);
      lanAddress = `${hostname}:${port || (protocol === 'wss:' ? 443 : 80)}`;
    } catch {} // The connection below reports what is wrong with it.
    return connectLive(async (transport) => {
      const matchedSaved = (await loadSavedHosts()).find((h) => h.wsURL === url);
      return transport.connectAndHandshakeWebSocket({
        wsURL: url,
        identity,
        adminKey,
        daemonPeerID: matchedSaved?.daemonPeerID || '',
        clientLabel: 'Browser Admin',
      });
    }, { transportKind: 'lan_https', lanAddress }, { wsURL: url, tlsFingerprint: tlsFingerprint || '' });
  }

  /** Shows the services as the daemon reports them now. */
  async function refreshServices(transport, { endsAction = false, error = '' } = {}) {
    const status = await transport.getStatus();
    if (activeTransport !== transport) return;
    const services = normalizeServices(status?.services);
    const session = window.__AFTERTALK_ADMIN_LIVE_SESSION__;
    if (session) Object.assign(session, { services, serviceCount: services.length });
    if (endsAction) (window.__AFTERTALK_ADMIN_SERVICE_REPORTS__ ??= []).push({ services, error });
    guiHandle?.updateAdminServices({ services, endsAction, error });
  }

  /** Starts, stops or restarts a service of the daemon. */
  async function runServiceAction({ serviceID, action }) {
    const transport = activeTransport;
    isServiceActionRunning = true;
    let error = '';
    try {
      await transport.serviceAction(serviceID, action);
    } catch (err) {
      error = String(err?.message || err);
    }
    try {
      await refreshServices(transport, { endsAction: true, error });
    } catch {
      // Without an answer the state is unknown, so the page says that the connection is lost.
      transport.close();
    } finally {
      isServiceActionRunning = false;
    }
  }

  // The daemon does not announce changes, such as those made on the host itself.
  setInterval(() => {
    const transport = activeTransport;
    if (!window.__AFTERTALK_ADMIN_LIVE_SESSION__ || !transport || isServiceActionRunning || document.hidden) return;
    refreshServices(transport).catch(() => transport.close());
  }, SERVICE_REFRESH_MS);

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
        omittedEntries: Number(listing.omitted_entries || 0),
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
    onAdminServiceAction(request) {
      if (!window.__AFTERTALK_ADMIN_LIVE_SESSION__ || !activeTransport) return false;
      void runServiceAction(request);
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

      // Automatic WebRTC reconnect on page reload when a previously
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
