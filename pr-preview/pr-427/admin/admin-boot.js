// admin-boot.js
// Thin WebAssembly host shim for `/admin/`:
// - Zero custom HTML/CSS UI replica — boots the real compiled Swift + Dear ImGui
//   Classic Mac OS 9 Platinum WebAssembly app directly onto `#aftertalk-canvas`
//   in standalone `adminMode` (no local virtual Macs booted).
// - Manages persistent Ed25519 browser identity in IndexedDB (`admin-crypto.mjs`),
//   WebRTC `"admin"` DataChannel / optional LAN WebSocket transport (`admin-webrtc.mjs`),
//   and hash-only `#key=...` / `#aftertalk://admin/...` deep-link pre-fill.
// - Shares the single compiled WASM module + assets staged in `../demo/` (with
//   automatic `./` fallback when served standalone from a single folder).

import { loadOrCreateBrowserIdentity } from './admin-crypto.mjs';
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
  // Prefer shared `../demo/` bundle (zero duplicate WASM compile on GitHub Pages);
  // fall back to `./` when served standalone from a single directory.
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

  window.__AFTERTALK_ADMIN_TRANSPORT_CLASS__ = BrowserAdminTransport;
  window.__AFTERTALK_BOOT_CONFIG__ = {
    assetBase,
    wasmURL: `${assetBase}/AfterTalkGUI.wasm`,
    adminMode: true,
    initialAdminKey,
    onReady({ afterTalkGUI }) {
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
