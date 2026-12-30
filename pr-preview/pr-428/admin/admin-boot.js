// admin-boot.js
// Thin WebAssembly host shim for `/admin/`:
// - Zero custom HTML/CSS UI replica — boots the real compiled Swift + Dear ImGui
//   Classic Mac OS 9 Platinum WebAssembly app directly onto `#aftertalk-canvas`
//   in standalone `adminMode` (no local virtual Macs booted).
// - Manages persistent Ed25519 browser identity in IndexedDB (`admin-crypto.mjs`),
//   real WebRTC `"admin"` DataChannel / air-gapped LAN WSS CBOR transport
//   (`admin-webrtc.mjs`), and hash-only `#key=...` / `#aftertalk://admin/...` pre-fill.
// - Shares the single compiled WASM module + assets staged in `../demo/` (with
//   automatic `./` fallback when served standalone from a single folder).

import { loadOrCreateBrowserIdentity, loadSavedHosts, saveRemoteHost } from './admin-crypto.mjs';
import { BrowserAdminTransport } from './admin-webrtc.mjs';

function extractHashKey() {
  const rawHash = window.location.hash.replace(/^#/, '');
  if (!rawHash) return '';
  if (rawHash.toLowerCase().startsWith('aftertalk://admin/')) {
    return decodeURIComponent(rawHash);
  }
  const params = new URLSearchParams(rawHash);
  return params.get('key') || '';
}

async function resolveAssetBase() {
  try {
    const res = await fetch('../demo/assets/icons-manifest.json', { method: 'HEAD' });
    if (res.ok) return '../demo';
  } catch (_) {}
  return '.';
}

async function startAdminApp() {
  const statusEl = document.getElementById('loading-status');
  const setStatus = (msg) => { if (statusEl) statusEl.textContent = msg; };

  setStatus('Loading browser admin identity (IndexedDB)...');
  const identity = await loadOrCreateBrowserIdentity();
  const assetBase = await resolveAssetBase();
  const initialAdminKey = extractHashKey();

  let activeTransport = null;
  let guiHandle = null;

  function disconnectTransport() {
    if (activeTransport) {
      try { activeTransport.close(); } catch {}
      activeTransport = null;
    }
    window.__AFTERTALK_ADMIN_LIVE_SESSION__ = null;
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
      const caps = status?.capabilities || {};
      const livePayload = {
        hostName: ack.hostName || status?.host_name || parsedURL.hostname,
        hostID: ack.hostID || status?.host_id || `lan-${lanAddress}`,
        daemonPeerID: ack.daemonPeerID || '',
        role: ack.role || 'admin',
        transport: 'lan_https',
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
      };

      await saveRemoteHost({
        id: livePayload.hostID,
        hostName: livePayload.hostName,
        daemonPeerID: livePayload.daemonPeerID,
        wsURL: url,
        tlsFingerprint: tlsFingerprint || '',
        role: livePayload.role,
        lastConnectedAt: new Date().toISOString(),
      });

      window.__AFTERTALK_ADMIN_LIVE_SESSION__ = {
        ...livePayload,
        serviceCount: Array.isArray(status?.services) ? status.services.length : 0,
        services: status?.services || [],
        pairedFresh: Boolean(ack.pairingResult),
      };

      guiHandle?.applyAdminLiveSession(livePayload);
    } catch (err) {
      const msg = String(err?.message || err);
      window.__AFTERTALK_ADMIN_LAST_ERROR__ = msg;
      guiHandle?.setAdminError(msg);
    }
  }

  window.__AFTERTALK_ADMIN_TRANSPORT_CLASS__ = BrowserAdminTransport;
  window.__AFTERTALK_BOOT_CONFIG__ = {
    assetBase,
    wasmURL: `${assetBase}/AfterTalkGUI.wasm`,
    adminMode: true,
    initialAdminKey,
    onAdminConnectLAN(opts) {
      void connectLiveLAN(opts);
      return true;
    },
    onAdminDisconnect() {
      disconnectTransport();
    },
    onReady({ afterTalkGUI }) {
      guiHandle = afterTalkGUI;
      window.addEventListener('hashchange', () => {
        const nextKey = extractHashKey();
        if (nextKey) afterTalkGUI.setAdminPrefillKey(nextKey);
      });
      window.__AFTERTALK_ADMIN_READY__ = {
        peerCode: identity.peerCode,
        fingerprint: identity.fingerprint,
        assetBase,
      };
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
