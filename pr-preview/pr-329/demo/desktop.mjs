// desktop.mjs
// Browser desktop shell coordinating:
// 1. Real `AfterTalkGUI.wasm` (WebGL2 Dear ImGui + Mac OS 9 Platinum)
// 2. Live Classic Mac OS emulators (Basilisk II WASM Workers)
// 3. Shared pure-JS IEEE 802.1D L2 learning Ethernet switch carrying live
//    EtherTalk Phase 2 (AARP, DDP, NBP, ATP, ASP, AFP) frames between all nodes.
// 4. Classic Platinum bottom taskbar with open window buttons, live clock, and
//    persistent AfterTalk system tray icon wired directly into SwiftImGui `SystemTray`
//    (`StatusBarController`).

import { L2EthernetSwitch } from './l2-switch.mjs';
import { VirtualTCPIPRouter } from './vnet/router.mjs';
import { WISP_PRESETS, resolveWispBootConfig } from './vnet/wisp.mjs';
import { BrowserP2PBridge, DEFAULT_ICE_SERVERS } from './p2p-bridge.mjs';
import { defaultBrowserDisplayName, deriveNodeIdentity } from './p2p-crypto.mjs';
import { startAfterTalkHost } from './aftertalk-host.mjs';
import { startBasiliskMachine } from './basilisk-host.mjs';
import { startSnowMachine } from './snow-host.mjs';
import { PrintPDFManager } from './print-pdf-manager.mjs';
import { WebSerialBridge } from './webserial-bridge.mjs';
import { DemoPersistenceStore } from './persistence.mjs';
import { enterBrowserProfile, resolveProfileConfig } from './profile-lock.mjs';
import { YoreFS, createWasiVfsBackend, mountAFPVolume } from './yorefs.mjs';
import { createGhosttyTerminalHost } from './terminal-host.mjs';

const MAX_RECENT_FRAMES = 200;

function resolveAssetBase(manifest) {
  const params = new URLSearchParams(location.search);
  const override =
    params.get('assets') ||
    params.get('assetBase') ||
    window.AFTERTALK_DEMO_ASSET_BASE ||
    manifest.assetBaseUrl ||
    manifest.defaultAssetBaseUrl ||
    './assets/';
  return override.endsWith('/') ? override : `${override}/`;
}

async function fetchBinaryWithProgress(url, label, onProgress) {
  const res = await fetch(url, { mode: 'cors', credentials: 'omit' });
  if (!res.ok) throw new Error(`Failed to fetch ${label} (${url}): HTTP ${res.status}`);
  const total = Number(res.headers.get('Content-Length') || 0);
  if (!res.body || !total) {
    const buf = new Uint8Array(await res.arrayBuffer());
    onProgress?.(label, buf.byteLength, buf.byteLength);
    return buf;
  }
  const reader = res.body.getReader();
  const chunks = [];
  let loaded = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    loaded += value.byteLength;
    onProgress?.(label, loaded, total);
  }
  const out = new Uint8Array(loaded);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.byteLength;
  }
  return out;
}

class DesktopWindowManager {
  constructor(stageEl) {
    this.stageEl = stageEl;
    this.zCounter = 10;
    this.activeId = null;
    this.windows = new Map();
    this.onFocusChange = null;
  }

  register(id, el, { onClose } = {}) {
    this.windows.set(id, { el, onClose });
    const titlebar = el.querySelector('.mac-titlebar');
    const closeBtn = el.querySelector('.mac-close-box');

    el.addEventListener('pointerdown', () => this.focus(id));

    if (closeBtn && onClose) {
      closeBtn.addEventListener('pointerdown', (e) => e.stopPropagation());
      closeBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        onClose();
      });
    }

    if (titlebar) {
      let dragging = false;
      let startX = 0;
      let startY = 0;
      let origLeft = 0;
      let origTop = 0;

      titlebar.addEventListener('pointerdown', (e) => {
        if (e.button !== 0 || e.target.closest('.mac-close-box')) return;
        this.focus(id);
        dragging = true;
        startX = e.clientX;
        startY = e.clientY;
        origLeft = el.offsetLeft;
        origTop = el.offsetTop;
        titlebar.setPointerCapture?.(e.pointerId);
        e.preventDefault();
      });

      titlebar.addEventListener('pointermove', (e) => {
        if (!dragging) return;
        const maxLeft = Math.max(0, this.stageEl.clientWidth - 120);
        const maxTop = Math.max(0, this.stageEl.clientHeight - 40);
        const left = Math.max(0, Math.min(maxLeft, origLeft + (e.clientX - startX)));
        const top = Math.max(0, Math.min(maxTop, origTop + (e.clientY - startY)));
        el.style.left = `${left}px`;
        el.style.top = `${top}px`;
      });

      const endDrag = () => { dragging = false; };
      titlebar.addEventListener('pointerup', endDrag);
      titlebar.addEventListener('pointercancel', endDrag);
    }
  }

  unregister(id) {
    this.windows.delete(id);
    if (this.activeId === id) {
      this.activeId = null;
      this.onFocusChange?.(null);
    }
  }

  focus(id) {
    const entry = this.windows.get(id);
    if (!entry) return;
    this.zCounter++;
    entry.el.style.zIndex = String(this.zCounter);
    if (this.activeId !== id) {
      for (const [wid, w] of this.windows.entries()) {
        w.el.classList.toggle('is-active', wid === id);
      }
      this.activeId = id;
      this.onFocusChange?.(id);
    }
  }
}

export async function bootDesktop(bootOptions = {}) {
  const stageEl = document.getElementById('desktop-stage');
  const iconsEl = document.getElementById('desktop-icons');
  const taskbarWindowsEl = document.getElementById('taskbar-windows');
  const trayBtn = document.getElementById('tray-aftertalk-btn');
  const trayMenuEl = document.getElementById('tray-menu');
  const desktopContextMenuEl = document.getElementById('desktop-context-menu');
  const trayNetworkBtn = document.getElementById('tray-network-btn');
  const trayNetworkDot = document.getElementById('tray-network-dot');
  const networkPopoverEl = document.getElementById('network-popover');
  const traySerialBtn = document.getElementById('tray-serial-btn');
  const traySerialDot = document.getElementById('tray-serial-dot');
  const serialPopoverEl = document.getElementById('serial-popover');
  const trayClockEl = document.getElementById('tray-clock');
  const bootOverlay = document.getElementById('boot-overlay');
  const bootStatus = document.getElementById('boot-status');
  const setBootStatus = (msg) => { if (bootStatus) bootStatus.textContent = msg; };

  const profileConfig = bootOptions.profileConfig ?? resolveProfileConfig(location.search);
  let profileOwnership = bootOptions.profileOwnership ?? null;
  if (!profileOwnership) {
    const profileState = window.afterTalkProfile || {
      profileId: profileConfig.profileId,
      lockName: profileConfig.lockName,
      dbName: profileConfig.dbName,
      ephemeral: profileConfig.ephemeral,
      state: 'acquiring',
    };
    window.afterTalkProfile = profileState;
    profileOwnership = await enterBrowserProfile({
      profileConfig,
      onStateChange(nextState) {
        profileState.state = nextState;
      },
    });
  }

  const persistence = new DemoPersistenceStore({ profileConfig });
  if (profileConfig.reset) {
    setBootStatus('Resetting saved AfterTalk demo data...');
    await persistence.reset();
    // Strip ?reset=1 so a subsequent reload preserves newly created state.
    try {
      const cleaned = new URL(location.href);
      cleaned.searchParams.delete('reset');
      history.replaceState(null, '', cleaned.toString());
    } catch {}
  }
  await persistence.open();

  const wm = new DesktopWindowManager(stageEl);

  // Recent frame ring buffer for live EtherTalk + TCP/IP telemetry and automated verification.
  let pulseNetworkTrayActivity = () => {};
  let scheduleDiscoveryRefresh = () => {};
  const recentFrames = [];
  const ethSwitch = new L2EthernetSwitch({
    onFrame(info) {
      recentFrames.push({ t: Math.round(performance.now()), ...info });
      if (recentFrames.length > MAX_RECENT_FRAMES) recentFrames.shift();
      pulseNetworkTrayActivity();
    },
    onTopologyChange(ev) {
      if (!ev || ev.portId === 'aftertalk' || ev.portId === 'vnet-router') return;
      scheduleDiscoveryRefresh(ev.type);
    },
  });

  // Userspace virtual TCP/IP router (`10.0.2.1/24`, DHCP `10.0.2.100-199`, DNS `aftertalk.internal`)
  // plugged directly into the shared L2 learning Ethernet switch.
  const vnetRouter = new VirtualTCPIPRouter({
    gatewayIp: '10.0.2.1',
    dhcpStart: '10.0.2.100',
    dhcpEnd: '10.0.2.199',
  });
  vnetRouter.attachToSwitch(ethSwitch, 'vnet-router');

  // Enable Wisp v1/v2 outbound TCP/UDP internet uplink by default on `/demo/`
  // using the public `mercury` relay preset (or saved user preference), with
  // clean `?wisp=off` / `?wisp=0` / `?nowisp=1` opt-out for offline/CI runs.
  const urlParams = new URLSearchParams(location.search);
  let onWispStateChange = () => {};
  const explicitWispParam = urlParams.has('wisp') || urlParams.has('nowisp');
  const wispBootConfig = resolveWispBootConfig(urlParams);
  let wispTarget = null;
  if (explicitWispParam) {
    if (wispBootConfig.enabled && wispBootConfig.url) {
      wispTarget = { url: wispBootConfig.url, wispVersion: wispBootConfig.wispVersion };
    }
  } else {
    const savedWisp = await persistence.getMeta('wisp');
    if (savedWisp && savedWisp.disabled === true) {
      wispTarget = null;
    } else if (savedWisp && typeof savedWisp.url === 'string' && savedWisp.url) {
      wispTarget = { url: savedWisp.url, wispVersion: savedWisp.wispVersion === 2 ? 2 : 1 };
    } else if (wispBootConfig.enabled && wispBootConfig.url) {
      wispTarget = { url: wispBootConfig.url, wispVersion: wispBootConfig.wispVersion };
    }
  }
  if (wispTarget) {
    try {
      vnetRouter.enableWisp({
        url: wispTarget.url,
        wispVersion: wispTarget.wispVersion,
        onStateChange: () => onWispStateChange(),
      });
    } catch {
      // Silently ignore invalid/unavailable Wisp config so demo boot never fails.
    }
  }

  // Browser P2P fabric: real persisted Ed25519 + X25519 + BIP-340 identity +
  // real Nostr WebSocket relays + standard browser RTCPeerConnection DataChannels (ZERO Wisp!).
  const noP2P = /^(1|true|yes)$/i.test(urlParams.get('nop2p') || '');
  const noNostr = /^(1|true|yes)$/i.test(urlParams.get('nonostr') || '')
    || /^(1|true|yes)$/i.test(urlParams.get('offline') || '');
  const noBroadcastChannel = /^(1|true|yes)$/i.test(urlParams.get('nobc') || '');
  const noIceServers = /^(1|true|yes)$/i.test(urlParams.get('noice') || '');
  const nostrRelaysParam = (urlParams.get('nostrRelays') || '')
    .split(',')
    .map((s) => s.trim())
    .filter((s) => /^wss?:\/\//i.test(s));
  const p2pSeedParam = (urlParams.get('p2pSeed') || '').trim();
  const savedSeedHex = await persistence.getMeta('p2pIdentitySeedHex');
  let p2pIdentity;
  if (/^[0-9a-fA-F]{64}$/.test(p2pSeedParam)) {
    p2pIdentity = deriveNodeIdentity(p2pSeedParam);
  } else if (typeof savedSeedHex === 'string' && /^[0-9a-fA-F]{64}$/.test(savedSeedHex)) {
    p2pIdentity = deriveNodeIdentity(savedSeedHex);
  } else {
    p2pIdentity = deriveNodeIdentity();
    await persistence.setMeta('p2pIdentitySeedHex', p2pIdentity.seedHex);
  }
  const p2pBridge = new BrowserP2PBridge({
    ethSwitch,
    identity: p2pIdentity,
    displayName: defaultBrowserDisplayName(p2pIdentity.fingerprint),
    zoneName: 'AfterTalk',
    roomName: 'aftertalk-lan',
    relays: nostrRelaysParam.length > 0 ? nostrRelaysParam : undefined,
    nostrDisabled: noNostr,
    BroadcastChannelImpl: noBroadcastChannel ? null : undefined,
    iceServers: noIceServers ? [] : DEFAULT_ICE_SERVERS,
    powDifficulty: nostrRelaysParam.length > 0 ? 8 : 12,
    onEvent(ev) {
      if (ev?.type === 'peer_connected' || ev?.type === 'peer_disconnected') {
        scheduleDiscoveryRefresh(ev.type);
      }
    },
  });
  if (nostrRelaysParam.length > 0) {
    p2pBridge._relaysLockedByUrl = true;
  }

  // Load machine catalog manifest
  const manifestRes = await fetch('./machines.json');
  if (!manifestRes.ok) throw new Error(`Failed to load machines.json (HTTP ${manifestRes.status})`);
  const manifest = await manifestRes.json();
  const assetBase = resolveAssetBase(manifest);

  // Running Classic Mac instances: machineId -> { spec, winEl, canvas, host, detachSwitch, state }
  const machines = new Map();

  // Automatic Light/Dark mode driven strictly by browser/OS `prefers-color-scheme`.
  const darkMediaQuery = window.matchMedia?.('(prefers-color-scheme: dark)');
  let currentTheme = darkMediaQuery?.matches ? 'dark' : 'light';
  let aftertalkHost = null;
  let yorefs = null;
  let terminalState = null; // { winEl, host }
  let terminalOpeningPromise = null;
  let syncMountedVolumeIcons = () => {};

  function updateThemeAwareIcons() {
    const isDark = currentTheme === 'dark';
    for (const img of document.querySelectorAll('img[data-light-src][data-dark-src]')) {
      img.src = isDark ? img.dataset.darkSrc : img.dataset.lightSrc;
    }
  }

  function applySystemTheme(isDark) {
    currentTheme = isDark ? 'dark' : 'light';
    document.documentElement.dataset.theme = currentTheme;
    updateThemeAwareIcons();
    aftertalkHost?.setSystemDarkMode(isDark);
    terminalState?.host?.setDarkMode(isDark);
  }
  applySystemTheme(currentTheme === 'dark');

  darkMediaQuery?.addEventListener?.('change', (e) => {
    applySystemTheme(Boolean(e.matches));
  });

  // Live taskbar clock (system local time)
  function updateClock() {
    if (!trayClockEl) return;
    trayClockEl.textContent = new Date().toLocaleTimeString([], {
      hour: 'numeric',
      minute: '2-digit',
    });
  }
  updateClock();
  setInterval(updateClock, 1000);

  // Taskbar open window buttons (AfterTalk + any running Classic Mac emulator windows)
  function renderTaskbarWindows() {
    if (!taskbarWindowsEl) return;
    taskbarWindowsEl.innerHTML = '';

    const addBtn = ({ id, title, iconUrl, darkIconUrl, pixelated, onClick }) => {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'taskbar-win-btn';
      if (wm.activeId === id) btn.classList.add('is-active');
      btn.dataset.taskbarId = id;
      const img = document.createElement('img');
      img.src = (currentTheme === 'dark' && darkIconUrl) ? darkIconUrl : iconUrl;
      img.alt = '';
      img.width = 16;
      img.height = 16;
      if (darkIconUrl) {
        img.dataset.lightSrc = iconUrl;
        img.dataset.darkSrc = darkIconUrl;
      }
      if (pixelated) img.classList.add('is-pixelated');
      const label = document.createElement('span');
      label.className = 'taskbar-win-label';
      label.textContent = title;
      btn.appendChild(img);
      btn.appendChild(label);
      btn.addEventListener('click', () => {
        closeAllTrayPopups();
        onClick();
      });
      taskbarWindowsEl.appendChild(btn);
    };

    addBtn({
      id: 'aftertalk',
      title: 'AfterTalk',
      iconUrl: './assets/Icons/aftertalk_32.png',
      darkIconUrl: './assets/Icons/aftertalk_32_dark.png',
      pixelated: false,
      onClick: () => {
        if ((aftertalkHost?.getWindowRects()?.length || 0) === 0) {
          aftertalkHost?.openChooser();
        }
        wm.focus('aftertalk');
      },
    });

    for (const [machineId, rec] of machines.entries()) {
      const winId = `machine-${machineId}`;
      addBtn({
        id: winId,
        title: rec.spec.name,
        iconUrl: rec.spec.icon,
        pixelated: rec.spec.pixelatedIcon !== false,
        onClick: () => wm.focus(winId),
      });
    }

    if (terminalState) {
      addBtn({
        id: 'terminal',
        title: 'Terminal',
        iconUrl: './terminal-32.png',
        pixelated: true,
        onClick: () => {
          wm.focus('terminal');
          terminalState?.host?.focus();
        },
      });
    }
  }

  // Upward Classic Platinum System Tray popups (AfterTalk menu, Virtual Network Status, WebSerial)
  let isTrayMenuOpen = false;
  let isDesktopContextMenuOpen = false;
  let isNetworkPopoverOpen = false;
  let isSerialPopoverOpen = false;
  let isWispCustomExpanded = false;
  let networkPopoverTimer = null;
  let serialPopoverTimer = null;
  let networkActivityClearTimer = null;
  let serialActivityClearTimer = null;
  let discoveryRefreshDebounceTimer = null;
  let lastDiscoveryRefreshAt = 0;
  let lastNetworkPulseAt = 0;
  let lastSerialPulseAt = 0;
  let lastSerialTrafficTotal = 0;

  // Network popover DOM nodes
  const netHeaderLed = document.getElementById('net-header-led');
  const netHeaderState = document.getElementById('net-header-state');
  const netAtLed = document.getElementById('net-at-led');
  const netAtNode = document.getElementById('net-at-node');
  const netPortsCount = document.getElementById('net-ports-count');
  const netPortsList = document.getElementById('net-ports-list');
  const netCntTotal = document.getElementById('net-cnt-total');
  const netCntAarp = document.getElementById('net-cnt-aarp');
  const netCntNbp = document.getElementById('net-cnt-nbp');
  const netCntAtp = document.getElementById('net-cnt-atp');
  const netCntAsp = document.getElementById('net-cnt-asp');
  const netCntPap = document.getElementById('net-cnt-pap');
  const netVnetCidr = document.getElementById('net-vnet-cidr');
  const netVnetGateway = document.getElementById('net-vnet-gateway');
  const netVnetLeasesSummary = document.getElementById('net-vnet-leases-summary');
  const netVnetLeasesList = document.getElementById('net-vnet-leases-list');
  const netVnetListeners = document.getElementById('net-vnet-listeners');
  const netWispLed = document.getElementById('net-wisp-led');
  const netWispStatus = document.getElementById('net-wisp-status');
  const netWispDetail = document.getElementById('net-wisp-detail');
  const netWispOffBtn = document.getElementById('net-wisp-off-btn');
  const netWispMercuryBtn = document.getElementById('net-wisp-mercury-btn');
  const netWispAnuraBtn = document.getElementById('net-wisp-anura-btn');
  const netWispCustomBtn = document.getElementById('net-wisp-custom-btn');
  const netWispForm = document.getElementById('net-wisp-form');
  const netWispUrlInput = document.getElementById('net-wisp-url');
  const netWispError = document.getElementById('net-wisp-error');
  const netP2pStatus = document.getElementById('net-p2p-status');

  // WebSerial popover DOM nodes
  const serialHeaderLed = document.getElementById('serial-header-led');
  const serialHeaderState = document.getElementById('serial-header-state');
  const serialUnsupportedNote = document.getElementById('serial-unsupported-note');
  const serialArapLed = document.getElementById('serial-arap-led');
  const serialArapStatus = document.getElementById('serial-arap-status');
  const serialArapBaud = document.getElementById('serial-arap-baud');
  const serialArapBtn = document.getElementById('serial-arap-btn');
  const serialArapTx = document.getElementById('serial-arap-tx');
  const serialArapRx = document.getElementById('serial-arap-rx');
  const serialArapError = document.getElementById('serial-arap-error');
  const serialTashTalkLed = document.getElementById('serial-tashtalk-led');
  const serialTashTalkStatus = document.getElementById('serial-tashtalk-status');
  const serialTashTalkBtn = document.getElementById('serial-tashtalk-btn');
  const serialTashTalkTxFrames = document.getElementById('serial-tashtalk-tx-frames');
  const serialTashTalkRxFrames = document.getElementById('serial-tashtalk-rx-frames');
  const serialTashTalkError = document.getElementById('serial-tashtalk-error');

  const WELL_KNOWN_TCP_PORTS = {
    407: 'Timbuktu',
    515: 'LPR',
    548: 'AFP',
    1417: 'Timbuktu',
    1984: 'Proxy',
    3031: 'ePPC',
    8080: 'Proxy',
  };
  const WELL_KNOWN_UDP_PORTS = {
    123: 'SNTP',
    427: 'SLP',
    3283: 'ANA',
    5353: 'mDNS',
  };

  let webSerial = null;

  pulseNetworkTrayActivity = () => {
    if (!trayNetworkDot) return;
    const now = performance.now();
    if (now - lastNetworkPulseAt < 180) return;
    lastNetworkPulseAt = now;
    trayNetworkDot.classList.add('is-activity');
    clearTimeout(networkActivityClearTimer);
    networkActivityClearTimer = setTimeout(() => {
      trayNetworkDot.classList.remove('is-activity');
    }, 150);
  };

  function resolveSwitchPortLabel(portId) {
    if (portId === 'aftertalk') return 'AfterTalk';
    if (portId === 'vnet-router') return 'Virtual Router';
    if (portId === 'tashtalk-webserial') return 'TashTalk LocalTalk';
    if (portId.startsWith('p2p:')) {
      const peer = p2pBridge.peers.get(portId.slice(4));
      return peer?.displayName ? `${peer.displayName} (P2P)` : 'P2P Peer';
    }
    const spec = manifest.machines.find((m) => m.id === portId);
    if (spec) return spec.name;
    return portId;
  }

  function resolveSwitchPortMac(portId, macTable, atStatus, vnetSnap) {
    if (portId === 'vnet-router') return vnetSnap?.gatewayMac || '—';
    for (const [mac, pid] of Object.entries(macTable || {})) {
      if (pid === portId) return mac;
    }
    if (portId === 'aftertalk' && atStatus?.mac) return atStatus.mac;
    return '—';
  }

  function formatVirtualListeners(vnetSnap) {
    const labels = [];
    const seen = new Set();
    const tcpList = [...(vnetSnap?.tcpListeners || [])].sort((a, b) => a.port - b.port);
    for (const l of tcpList) {
      const key = `tcp:${l.port}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const name = WELL_KNOWN_TCP_PORTS[l.port] || 'TCP';
      labels.push(`${name} :${l.port}`);
    }
    const udpList = [...(vnetSnap?.udpSockets || [])]
      .filter((s) => s.port > 0 && s.port < 49152)
      .sort((a, b) => a.port - b.port);
    for (const s of udpList) {
      const key = `udp:${s.port}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const name = WELL_KNOWN_UDP_PORTS[s.port] || 'UDP';
      labels.push(`${name} :${s.port}`);
    }
    return labels.length > 0 ? labels.join(', ') : 'None';
  }

  function formatP2PStatus(p2pSnap) {
    if (!p2pSnap?.running) return 'Offline';
    const count = p2pSnap.peers?.length || 0;
    if (count === 0) return 'Listening (0 peers)';
    return `${count} peer${count === 1 ? '' : 's'} connected`;
  }

  function formatByteCount(bytes) {
    const n = Math.max(0, Number(bytes) || 0);
    if (n < 1024) return `${n} B`;
    if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
    return `${(n / (1024 * 1024)).toFixed(2)} MB`;
  }

  function formatWispPresetName(wisp) {
    if (!wisp?.enabled) return null;
    if (wisp.presetId === 'mercury' || wisp.url === WISP_PRESETS.mercury.url) return 'Mercury';
    if (wisp.presetId === 'anura' || wisp.url === WISP_PRESETS.anura.url) return 'Anura';
    return null;
  }

  function formatWispStatusText(wisp) {
    if (!wisp?.enabled) return 'Off';
    if (wisp.connected) {
      const preset = formatWispPresetName(wisp);
      return preset ? `Connected (${preset})` : 'Connected';
    }
    if (wisp.state === 'unavailable') return 'Offline / Relay unavailable';
    return 'Connecting…';
  }

  function pulseSerialTrayActivity() {
    if (!traySerialDot) return;
    const now = performance.now();
    if (now - lastSerialPulseAt < 180) return;
    lastSerialPulseAt = now;
    traySerialDot.classList.add('is-activity');
    clearTimeout(serialActivityClearTimer);
    serialActivityClearTimer = setTimeout(() => {
      traySerialDot.classList.remove('is-activity');
    }, 150);
  }

  function setSerialError(el, message) {
    if (!el) return;
    if (message) {
      el.textContent = message;
      el.classList.remove('hidden');
    } else {
      el.textContent = '';
      el.classList.add('hidden');
    }
  }

  function isUserCancelledSerialError(err) {
    const name = String(err?.name || '');
    const msg = String(err?.message || '');
    return name === 'NotFoundError' || name === 'AbortError' || /no port selected|cancel/i.test(msg);
  }

  function updateSerialTrayIndicator() {
    const serialSnap = webSerial?.getStatus() || {
      supported: typeof navigator !== 'undefined' && 'serial' in navigator && typeof navigator.serial?.requestPort === 'function',
      arapPortOpen: false,
      tashtalkPortOpen: false,
      arapRxBytes: 0,
      arapTxBytes: 0,
      tashtalkFramesRx: 0,
      tashtalkFramesTx: 0,
      rxBytes: 0,
      txBytes: 0,
    };
    const isConnected = Boolean(serialSnap.arapPortOpen || serialSnap.tashtalkPortOpen);
    const trafficTotal = (serialSnap.rxBytes || 0)
      + (serialSnap.txBytes || 0)
      + (serialSnap.tashtalkFramesRx || 0)
      + (serialSnap.tashtalkFramesTx || 0);
    if (isConnected && trafficTotal > lastSerialTrafficTotal) {
      pulseSerialTrayActivity();
    }
    lastSerialTrafficTotal = trafficTotal;

    if (traySerialDot) {
      traySerialDot.classList.toggle('is-connected', isConnected);
      if (!isConnected) traySerialDot.classList.remove('is-activity');
    }

    if (traySerialBtn) {
      if (!serialSnap.supported) {
        traySerialBtn.title = 'WebSerial: Unavailable (requires Chromium-based browser)';
      } else if (!isConnected) {
        traySerialBtn.title = 'WebSerial: Idle (ARAP Modem & TashTalk LocalTalk)';
      } else {
        const parts = [];
        if (serialSnap.arapPortOpen) {
          parts.push(`ARAP (${serialSnap.arapBaudRate || 57600} bps, TX ${formatByteCount(serialSnap.arapTxBytes)} / RX ${formatByteCount(serialSnap.arapRxBytes)})`);
        }
        if (serialSnap.tashtalkPortOpen) {
          parts.push(`TashTalk (1 Mbps, TX ${serialSnap.tashtalkFramesTx || 0} / RX ${serialSnap.tashtalkFramesRx || 0} frames)`);
        }
        traySerialBtn.title = `WebSerial: ${parts.join(' • ')}`;
      }
    }
  }

  function renderSerialPopover() {
    updateSerialTrayIndicator();
    if (!isSerialPopoverOpen) return;

    const serialSnap = webSerial?.getStatus() || {
      supported: false,
      arapPortOpen: false,
      tashtalkPortOpen: false,
      arapLabel: null,
      tashtalkLabel: null,
      arapBaudRate: null,
      arapTxBytes: 0,
      arapRxBytes: 0,
      tashtalkFramesTx: 0,
      tashtalkFramesRx: 0,
    };
    const supported = Boolean(serialSnap.supported);
    const anyConnected = Boolean(serialSnap.arapPortOpen || serialSnap.tashtalkPortOpen);

    if (serialHeaderLed) {
      serialHeaderLed.classList.toggle('is-online', anyConnected);
    }
    if (serialHeaderState) {
      if (!supported) serialHeaderState.textContent = 'Unavailable';
      else serialHeaderState.textContent = anyConnected ? 'Connected' : 'Idle';
    }
    if (serialUnsupportedNote) {
      serialUnsupportedNote.classList.toggle('hidden', supported);
    }

    // ARAP Dial-In Modem section
    if (serialArapLed) {
      serialArapLed.classList.toggle('is-online', Boolean(serialSnap.arapPortOpen));
    }
    if (serialArapStatus) {
      if (serialSnap.arapPortOpen) {
        const label = serialSnap.arapLabel || `Connected (${serialSnap.arapBaudRate || 57600} bps)`;
        serialArapStatus.textContent = label;
        serialArapStatus.title = `${label} (${serialSnap.arapBaudRate || 57600} bps)`;
      } else {
        serialArapStatus.textContent = 'Disconnected';
        serialArapStatus.title = '';
      }
    }
    if (serialArapBaud) {
      serialArapBaud.disabled = !supported || Boolean(serialSnap.arapPortOpen);
      if (serialSnap.arapPortOpen && serialSnap.arapBaudRate) {
        const val = String(serialSnap.arapBaudRate);
        if (Array.from(serialArapBaud.options).some((o) => o.value === val)) {
          serialArapBaud.value = val;
        }
      }
    }
    if (serialArapBtn) {
      serialArapBtn.disabled = !supported && !serialSnap.arapPortOpen;
      serialArapBtn.textContent = serialSnap.arapPortOpen ? 'Disconnect' : 'Connect Serial Port…';
    }
    if (serialArapTx) serialArapTx.textContent = formatByteCount(serialSnap.arapTxBytes || 0);
    if (serialArapRx) serialArapRx.textContent = formatByteCount(serialSnap.arapRxBytes || 0);

    // TashTalk / LocalTalk Bridge section
    if (serialTashTalkLed) {
      serialTashTalkLed.classList.toggle('is-online', Boolean(serialSnap.tashtalkPortOpen));
    }
    if (serialTashTalkStatus) {
      if (serialSnap.tashtalkPortOpen) {
        const label = serialSnap.tashtalkLabel || 'Connected (1 Mbps)';
        serialTashTalkStatus.textContent = label;
        serialTashTalkStatus.title = label;
      } else {
        serialTashTalkStatus.textContent = 'Disconnected';
        serialTashTalkStatus.title = '';
      }
    }
    if (serialTashTalkBtn) {
      serialTashTalkBtn.disabled = !supported && !serialSnap.tashtalkPortOpen;
      serialTashTalkBtn.textContent = serialSnap.tashtalkPortOpen ? 'Disconnect' : 'Connect TashTalk…';
    }
    if (serialTashTalkTxFrames) serialTashTalkTxFrames.textContent = String(serialSnap.tashtalkFramesTx || 0);
    if (serialTashTalkRxFrames) serialTashTalkRxFrames.textContent = String(serialSnap.tashtalkFramesRx || 0);
  }

  function closeSerialPopover() {
    if (!isSerialPopoverOpen) return;
    isSerialPopoverOpen = false;
    if (serialPopoverTimer) {
      clearInterval(serialPopoverTimer);
      serialPopoverTimer = null;
    }
    serialPopoverEl?.classList.add('hidden');
    traySerialBtn?.classList.remove('is-open');
    traySerialBtn?.setAttribute('aria-expanded', 'false');
    setSerialError(serialArapError, '');
    setSerialError(serialTashTalkError, '');
  }

  function openSerialPopover() {
    if (!serialPopoverEl) return;
    closeTrayMenu();
    closeNetworkPopover();
    isSerialPopoverOpen = true;
    serialPopoverEl.classList.remove('hidden');
    traySerialBtn?.classList.add('is-open');
    traySerialBtn?.setAttribute('aria-expanded', 'true');
    renderSerialPopover();
    if (serialPopoverTimer) clearInterval(serialPopoverTimer);
    serialPopoverTimer = setInterval(renderSerialPopover, 500);
  }

  function updateNetworkTrayIndicator() {
    const atStatus = aftertalkHost?.getStatus() || null;
    const swSnap = ethSwitch.snapshot();
    const wisp = vnetRouter.wispStatus();
    const nodeAddr = atStatus?.nodeAddress || null;
    const isOnline = Boolean(nodeAddr);
    const wispConnecting = Boolean(wisp.enabled && !wisp.connected && wisp.state !== 'unavailable');
    const wispConnected = Boolean(wisp.enabled && wisp.connected);

    if (trayNetworkDot) {
      trayNetworkDot.classList.toggle('is-online', isOnline && !wispConnected && !wispConnecting);
      trayNetworkDot.classList.toggle('is-wisp-connecting', wispConnecting);
      trayNetworkDot.classList.toggle('is-wisp-connected', wispConnected);
    }

    if (trayNetworkBtn) {
      const portCount = swSnap.ports.length;
      const frameCount = swSnap.stats.totalFrames;
      const parts = [
        `AppleTalk LAN: ${nodeAddr || 'Starting…'}`,
        `${portCount} port${portCount === 1 ? '' : 's'}`,
        `${frameCount} frame${frameCount === 1 ? '' : 's'}`,
      ];
      if (wisp.enabled) {
        parts.push(`Wisp: ${formatWispStatusText(wisp)}`);
      }
      trayNetworkBtn.title = parts.join(' • ');
    }
  }

  function setWispError(message) {
    if (!netWispError) return;
    if (message) {
      netWispError.textContent = message;
      netWispError.classList.remove('hidden');
    } else {
      netWispError.textContent = '';
      netWispError.classList.add('hidden');
    }
  }

  function renderNetworkPopover() {
    updateNetworkTrayIndicator();
    if (!isNetworkPopoverOpen) return;

    const atStatus = aftertalkHost?.getStatus() || null;
    const swSnap = ethSwitch.snapshot();
    const vnetSnap = vnetRouter.snapshot();
    const wisp = vnetSnap.wisp || vnetRouter.wispStatus();
    const p2pSnap = p2pBridge.snapshot();

    const nodeAddr = atStatus?.nodeAddress || null;
    const isOnline = Boolean(nodeAddr);
    const wispConnected = Boolean(wisp.enabled && wisp.connected);
    const wispConnecting = Boolean(wisp.enabled && !wisp.connected && wisp.state !== 'unavailable');

    if (netHeaderLed) {
      netHeaderLed.classList.toggle('is-online', isOnline && !wispConnected && !wispConnecting);
      netHeaderLed.classList.toggle('is-wisp', wispConnected);
      netHeaderLed.classList.toggle('is-connecting', wispConnecting);
    }
    if (netHeaderState) {
      if (wispConnected) netHeaderState.textContent = 'LAN + Wisp';
      else if (wispConnecting) netHeaderState.textContent = 'LAN • Wisp…';
      else netHeaderState.textContent = isOnline ? 'Online' : 'Starting…';
    }

    if (netAtLed) {
      netAtLed.classList.toggle('is-online', isOnline);
    }
    if (netAtNode) {
      netAtNode.textContent = nodeAddr || 'Starting…';
    }

    if (netPortsCount) {
      netPortsCount.textContent = String(swSnap.ports.length);
    }
    if (netPortsList) {
      netPortsList.innerHTML = '';
      if (swSnap.ports.length === 0) {
        const empty = document.createElement('div');
        empty.className = 'net-empty';
        empty.textContent = 'No connected ports';
        netPortsList.appendChild(empty);
      } else {
        // Order: AfterTalk first, then Classic Mac machines, then Virtual Router & bridges
        const sortedPorts = [...swSnap.ports].sort((a, b) => {
          const rank = (id) => {
            if (id === 'aftertalk') return 0;
            if (manifest.machines.some((m) => m.id === id)) return 1;
            if (id === 'vnet-router') return 2;
            return 3;
          };
          return rank(a) - rank(b) || a.localeCompare(b);
        });
        for (const portId of sortedPorts) {
          const row = document.createElement('div');
          row.className = 'net-port-row';
          row.dataset.portId = portId;

          const nameSpan = document.createElement('span');
          nameSpan.className = 'net-port-name';
          nameSpan.textContent = resolveSwitchPortLabel(portId);

          const mac = resolveSwitchPortMac(portId, swSnap.macTable, atStatus, vnetSnap);
          const tx = swSnap.stats.perPortTx?.[portId] || 0;
          const rx = swSnap.stats.perPortRx?.[portId] || 0;
          const metaSpan = document.createElement('span');
          metaSpan.className = 'net-port-meta';
          metaSpan.textContent = `${mac} · ${tx + rx}`;
          metaSpan.title = `MAC ${mac} (TX ${tx}, RX ${rx})`;

          row.appendChild(nameSpan);
          row.appendChild(metaSpan);
          netPortsList.appendChild(row);
        }
      }
    }

    if (netCntTotal) netCntTotal.textContent = String(swSnap.stats.totalFrames || 0);
    if (netCntAarp) netCntAarp.textContent = String(swSnap.stats.aarpFrames || 0);
    if (netCntNbp) netCntNbp.textContent = String(swSnap.stats.nbpFrames || 0);
    if (netCntAtp) netCntAtp.textContent = String(swSnap.stats.atpFrames || 0);
    if (netCntAsp) netCntAsp.textContent = String(swSnap.stats.aspAfpFrames || 0);
    if (netCntPap) netCntPap.textContent = String(swSnap.stats.papFrames || 0);

    if (netVnetCidr) netVnetCidr.textContent = `${vnetSnap.gatewayIp}/24`;
    if (netVnetGateway) netVnetGateway.textContent = `${vnetSnap.gatewayIp} (${vnetSnap.gatewayMac})`;

    const leases = vnetSnap.dhcpLeases || [];
    if (netVnetLeasesSummary) {
      netVnetLeasesSummary.textContent = leases.length === 0
        ? '0 active (10.0.2.100–199)'
        : `${leases.length} active`;
    }
    if (netVnetLeasesList) {
      if (leases.length === 0) {
        netVnetLeasesList.classList.add('hidden');
        netVnetLeasesList.innerHTML = '';
      } else {
        netVnetLeasesList.classList.remove('hidden');
        netVnetLeasesList.innerHTML = '';
        for (const lease of leases) {
          const row = document.createElement('div');
          row.className = 'net-port-row';
          const left = document.createElement('span');
          left.className = 'net-port-name net-mono';
          left.textContent = lease.ip;
          const right = document.createElement('span');
          right.className = 'net-port-meta';
          right.textContent = lease.hostname ? `${lease.hostname} · ${lease.mac}` : lease.mac;
          row.appendChild(left);
          row.appendChild(right);
          netVnetLeasesList.appendChild(row);
        }
      }
    }
    if (netVnetListeners) {
      netVnetListeners.textContent = formatVirtualListeners(vnetSnap);
    }

    if (netWispLed) {
      netWispLed.classList.toggle('is-wisp', wispConnected);
      netWispLed.classList.toggle('is-connecting', wispConnecting);
    }
    if (netWispStatus) {
      netWispStatus.textContent = formatWispStatusText(wisp);
    }
    if (netWispDetail) {
      if (!wisp.enabled) {
        netWispDetail.textContent = '';
        netWispDetail.title = '';
      } else {
        try {
          const host = new URL(wisp.url).host;
          const ver = wisp.protocolVersion ? `v${wisp.protocolVersion} ` : '';
          netWispDetail.textContent = `${ver}${host}`;
          netWispDetail.title = wisp.url;
        } catch {
          netWispDetail.textContent = wisp.url;
          netWispDetail.title = wisp.url;
        }
      }
    }
    const isMercury = wisp.enabled && wisp.url === WISP_PRESETS.mercury.url;
    const isAnura = wisp.enabled && wisp.url === WISP_PRESETS.anura.url;
    const isCustomActive = wisp.enabled && !isMercury && !isAnura;
    const showCustomForm = isWispCustomExpanded || isCustomActive;
    netWispOffBtn?.classList.toggle('is-active', !showCustomForm && !wisp.enabled);
    netWispMercuryBtn?.classList.toggle('is-active', !showCustomForm && isMercury);
    netWispAnuraBtn?.classList.toggle('is-active', !showCustomForm && isAnura);
    netWispCustomBtn?.classList.toggle('is-active', showCustomForm);
    netWispForm?.classList.toggle('hidden', !showCustomForm);
    if (netWispUrlInput && document.activeElement !== netWispUrlInput && isCustomActive) {
      netWispUrlInput.value = wisp.url;
    }

    if (netP2pStatus) netP2pStatus.textContent = formatP2PStatus(p2pSnap);
  }

  onWispStateChange = () => {
    updateNetworkTrayIndicator();
    if (isNetworkPopoverOpen) renderNetworkPopover();
  };

  function closeNetworkPopover() {
    if (!isNetworkPopoverOpen) return;
    isNetworkPopoverOpen = false;
    isWispCustomExpanded = false;
    if (networkPopoverTimer) {
      clearInterval(networkPopoverTimer);
      networkPopoverTimer = null;
    }
    networkPopoverEl?.classList.add('hidden');
    trayNetworkBtn?.classList.remove('is-open');
    trayNetworkBtn?.setAttribute('aria-expanded', 'false');
    setWispError('');
  }

  function openNetworkPopover() {
    if (!networkPopoverEl) return;
    closeTrayMenu();
    closeSerialPopover();
    isNetworkPopoverOpen = true;
    networkPopoverEl.classList.remove('hidden');
    trayNetworkBtn?.classList.add('is-open');
    trayNetworkBtn?.setAttribute('aria-expanded', 'true');
    renderNetworkPopover();
    if (networkPopoverTimer) clearInterval(networkPopoverTimer);
    networkPopoverTimer = setInterval(renderNetworkPopover, 500);
  }

  function closeTrayMenu() {
    if (!isTrayMenuOpen) return;
    isTrayMenuOpen = false;
    trayMenuEl?.classList.add('hidden');
    trayBtn?.classList.remove('is-open');
    trayBtn?.setAttribute('aria-expanded', 'false');
  }

  function closeDesktopContextMenu() {
    if (!isDesktopContextMenuOpen) return;
    isDesktopContextMenuOpen = false;
    desktopContextMenuEl?.classList.add('hidden');
    if (desktopContextMenuEl) {
      desktopContextMenuEl.innerHTML = '';
      delete desktopContextMenuEl.dataset.mountPath;
    }
  }

  function closeAllTrayPopups() {
    closeTrayMenu();
    closeDesktopContextMenu();
    closeNetworkPopover();
    closeSerialPopover();
  }

  function renderTrayMenuList(container, items) {
    let addedAny = false;
    let lastWasSeparator = false;

    for (const item of items) {
      if (item.kind === 'separator' || item.isSeparator) {
        if (!addedAny || lastWasSeparator) continue;
        const sep = document.createElement('div');
        sep.className = 'tray-menu-sep';
        sep.setAttribute('role', 'separator');
        container.appendChild(sep);
        lastWasSeparator = true;
        continue;
      }

      if (item.kind === 'sectionHeader') {
        if (addedAny && !lastWasSeparator) {
          const sep = document.createElement('div');
          sep.className = 'tray-menu-sep';
          sep.setAttribute('role', 'separator');
          container.appendChild(sep);
        }
        const hdr = document.createElement('div');
        hdr.className = 'tray-menu-header';
        hdr.textContent = item.title || '';
        container.appendChild(hdr);
        addedAny = true;
        lastWasSeparator = false;
        continue;
      }

      if (item.kind === 'submenu') {
        const host = document.createElement('div');
        host.className = 'tray-submenu-host';
        const row = document.createElement('button');
        row.type = 'button';
        row.className = 'tray-menu-item';
        row.setAttribute('role', 'menuitem');
        row.setAttribute('aria-haspopup', 'menu');
        row.setAttribute('aria-expanded', 'false');
        if (item.title) row.dataset.trayTitle = item.title;
        if (!item.isEnabled) {
          row.classList.add('is-disabled');
          row.disabled = true;
        }
        row.innerHTML = `
          <span class="tray-menu-check"></span>
          <span class="tray-menu-label"></span>
          <span class="tray-menu-arrow">▸</span>
        `;
        row.querySelector('.tray-menu-label').textContent = item.title || '';
        row.addEventListener('click', (e) => {
          e.stopPropagation();
          const nowOpen = host.classList.toggle('is-open');
          row.setAttribute('aria-expanded', nowOpen ? 'true' : 'false');
        });
        host.appendChild(row);

        const subPanel = document.createElement('div');
        subPanel.className = 'tray-submenu-panel';
        subPanel.setAttribute('role', 'menu');
        if (item.title) subPanel.dataset.traySubmenu = item.title;
        renderTrayMenuList(subPanel, item.submenu || []);
        host.appendChild(subPanel);
        container.appendChild(host);
        addedAny = true;
        lastWasSeparator = false;
        continue;
      }

      const row = document.createElement('button');
      row.type = 'button';
      row.className = 'tray-menu-item';
      row.setAttribute('role', typeof item.isChecked === 'boolean' ? 'menuitemcheckbox' : 'menuitem');
      if (typeof item.isChecked === 'boolean') {
        row.setAttribute('aria-checked', item.isChecked ? 'true' : 'false');
        row.dataset.trayChecked = item.isChecked ? 'true' : 'false';
      }
      if (item.id) row.dataset.trayItemId = String(item.id);
      if (item.title) row.dataset.trayTitle = item.title;
      if (!item.isEnabled) {
        row.classList.add('is-disabled');
        row.disabled = true;
      }
      const checkSpan = document.createElement('span');
      checkSpan.className = 'tray-menu-check';
      checkSpan.textContent = item.isChecked === true ? '✓' : '';

      const labelSpan = document.createElement('span');
      labelSpan.className = 'tray-menu-label';
      labelSpan.textContent = item.title || '';

      row.appendChild(checkSpan);
      row.appendChild(labelSpan);

      if (item.isEnabled && item.id > 0) {
        row.addEventListener('click', (e) => {
          e.stopPropagation();
          closeTrayMenu();
          aftertalkHost?.invokeTrayItem(item.id);
          const isHidingAfterTalk = item.title === 'Show AfterTalk' && item.isChecked === true;
          if (item.title !== 'Quit AfterTalk' && !isHidingAfterTalk) {
            wm.focus('aftertalk');
          }
        });
      }
      container.appendChild(row);
      addedAny = true;
      lastWasSeparator = false;
    }
  }

  function openTrayMenu() {
    if (!trayMenuEl || !aftertalkHost) return;
    closeNetworkPopover();
    closeSerialPopover();
    const snapshot = aftertalkHost.getTrayMenu();
    if (snapshot?.tooltip && trayBtn) {
      trayBtn.title = snapshot.tooltip;
    }
    trayMenuEl.innerHTML = '';
    renderTrayMenuList(trayMenuEl, snapshot?.items || []);
    trayMenuEl.classList.remove('hidden');
    trayBtn?.classList.add('is-open');
    trayBtn?.setAttribute('aria-expanded', 'true');
    isTrayMenuOpen = true;
  }

  trayBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    if (isTrayMenuOpen) closeTrayMenu();
    else openTrayMenu();
  });

  trayNetworkBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    if (isNetworkPopoverOpen) closeNetworkPopover();
    else openNetworkPopover();
  });

  traySerialBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    if (isSerialPopoverOpen) closeSerialPopover();
    else openSerialPopover();
  });

  serialArapBtn?.addEventListener('click', async (e) => {
    e.stopPropagation();
    if (!webSerial) return;
    setSerialError(serialArapError, '');
    const st = webSerial.getStatus();
    if (st.arapPortOpen) {
      try {
        await webSerial.closeArap('Disconnected by user');
      } catch (err) {
        setSerialError(serialArapError, String(err?.message || err));
      }
      renderSerialPopover();
      return;
    }
    const baudRate = Number(serialArapBaud?.value || 57600) || 57600;
    try {
      await webSerial.openArap({ baudRate, hardwareFlowControl: true });
    } catch (err) {
      if (!isUserCancelledSerialError(err)) {
        setSerialError(serialArapError, String(err?.message || err));
      }
    }
    renderSerialPopover();
  });

  serialTashTalkBtn?.addEventListener('click', async (e) => {
    e.stopPropagation();
    if (!webSerial) return;
    setSerialError(serialTashTalkError, '');
    const st = webSerial.getStatus();
    if (st.tashtalkPortOpen) {
      try {
        await webSerial.closeTashTalk('Disconnected by user');
      } catch (err) {
        setSerialError(serialTashTalkError, String(err?.message || err));
      }
      renderSerialPopover();
      return;
    }
    try {
      await webSerial.openTashTalk({ baudRate: 1_000_000, hardwareFlowControl: true });
    } catch (err) {
      if (!isUserCancelledSerialError(err)) {
        setSerialError(serialTashTalkError, String(err?.message || err));
      }
    }
    renderSerialPopover();
  });

  netWispOffBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    isWispCustomExpanded = false;
    setWispError('');
    vnetRouter.disableWisp();
    void persistence.setMeta('wisp', { disabled: true });
    renderNetworkPopover();
  });

  netWispMercuryBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    isWispCustomExpanded = false;
    setWispError('');
    try {
      vnetRouter.enableWisp({ url: 'mercury', onStateChange: () => onWispStateChange() });
      void persistence.setMeta('wisp', { url: 'mercury', wispVersion: 1 });
    } catch (err) {
      setWispError(String(err?.message || err));
    }
    renderNetworkPopover();
  });

  netWispAnuraBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    isWispCustomExpanded = false;
    setWispError('');
    try {
      vnetRouter.enableWisp({ url: 'anura', onStateChange: () => onWispStateChange() });
      void persistence.setMeta('wisp', { url: 'anura', wispVersion: 1 });
    } catch (err) {
      setWispError(String(err?.message || err));
    }
    renderNetworkPopover();
  });

  netWispCustomBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    isWispCustomExpanded = true;
    setWispError('');
    renderNetworkPopover();
    netWispUrlInput?.focus();
  });

  netWispForm?.addEventListener('submit', (e) => {
    e.preventDefault();
    e.stopPropagation();
    const raw = netWispUrlInput?.value?.trim() || '';
    if (!raw) {
      setWispError('Enter a Wisp relay URL (ws:// or wss://).');
      return;
    }
    setWispError('');
    try {
      vnetRouter.enableWisp({ url: raw, onStateChange: () => onWispStateChange() });
      void persistence.setMeta('wisp', { url: raw, wispVersion: 1 });
    } catch (err) {
      setWispError(String(err?.message || err));
    }
    renderNetworkPopover();
  });

  window.addEventListener('pointerdown', (e) => {
    if (isTrayMenuOpen && !e.target.closest('#tray-menu, #tray-aftertalk-btn')) {
      closeTrayMenu();
    }
    if (isDesktopContextMenuOpen && !e.target.closest('#desktop-context-menu')) {
      closeDesktopContextMenu();
    }
    if (isNetworkPopoverOpen && !e.target.closest('#network-popover, #tray-network-btn')) {
      closeNetworkPopover();
    }
    if (isSerialPopoverOpen && !e.target.closest('#serial-popover, #tray-serial-btn')) {
      closeSerialPopover();
    }
  });

  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      if (isTrayMenuOpen) closeTrayMenu();
      if (isDesktopContextMenuOpen) closeDesktopContextMenu();
      if (isNetworkPopoverOpen) closeNetworkPopover();
      if (isSerialPopoverOpen) closeSerialPopover();
    }
  });

  window.addEventListener('resize', closeDesktopContextMenu);

  const networkIndicatorInterval = setInterval(() => {
    updateNetworkTrayIndicator();
    updateSerialTrayIndicator();
  }, 1000);

  // Automatic event-driven AppleTalk discovery refresh (debounced on switch port/MAC
  // topology changes, P2P peer events, and WebSerial connects) plus a gentle 15s
  // background poll while the page is visible.
  let shuttingDown = false;
  scheduleDiscoveryRefresh = (_reason, delayMs = 350) => {
    if (shuttingDown || !aftertalkHost) return;
    if (discoveryRefreshDebounceTimer) return;
    const elapsed = performance.now() - lastDiscoveryRefreshAt;
    const waitMs = Math.max(delayMs, elapsed < 1000 ? 1000 - elapsed : 0);
    discoveryRefreshDebounceTimer = setTimeout(() => {
      discoveryRefreshDebounceTimer = null;
      if (shuttingDown || !aftertalkHost) return;
      lastDiscoveryRefreshAt = performance.now();
      aftertalkHost.triggerDiscoveryRefresh();
    }, waitMs);
  };
  const discoveryPollInterval = setInterval(() => {
    if (shuttingDown || !aftertalkHost) return;
    if (typeof document !== 'undefined' && document.visibilityState !== 'visible') return;
    lastDiscoveryRefreshAt = performance.now();
    aftertalkHost.triggerDiscoveryRefresh();
  }, 15_000);

  // 1. Mount AfterTalk as a full-viewport transparent WebGL2 overlay so every AfterTalk
  // Platinum window (Chooser, File Browsers, Settings, Get Info) floats independently right
  // on the desktop alongside Classic Mac emulator windows and desktop icons!
  const aftertalkCanvas = document.getElementById('aftertalk-canvas');
  const printBannerEl = document.getElementById('print-banner');
  wm.register('aftertalk', aftertalkCanvas);
  wm.focus('aftertalk');

  wm.onFocusChange = (activeId) => {
    aftertalkHost?.setFocused(activeId === 'aftertalk');
    if (activeId === 'terminal') {
      terminalState?.host?.focus();
    }
    renderTaskbarWindows();
  };

  const fallbackR2Base = manifest.defaultAssetBaseUrl
    ? (manifest.defaultAssetBaseUrl.endsWith('/') ? manifest.defaultAssetBaseUrl : `${manifest.defaultAssetBaseUrl}/`)
    : 'https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/demo/';

  const printManager = new PrintPDFManager({
    bannerEl: printBannerEl,
    gsBaseUrl: `${assetBase}gs/`,
    fallbackGsBaseUrl: `${fallbackR2Base}gs/`,
    onJobStatus: (jobID, status, pdfByteCount, detail, filename) => {
      aftertalkHost?.reportPrintJobStatus(jobID, status, pdfByteCount, detail, filename);
    },
    onOpenQueue: () => {
      aftertalkHost?.openPrinters();
      wm.focus('aftertalk');
    },
  });

  // Browser WebSerial bridge for ARAP Dial-In modems and TashTalk LocalTalk hardware
  let prevArapPortOpen = false;
  let prevTashTalkPortOpen = false;
  webSerial = new WebSerialBridge({
    ethSwitch,
    onArapRx: (bytes) => aftertalkHost?.receiveSerial(bytes),
    onArapDisconnect: (reason) => aftertalkHost?.notifySerialDisconnected(reason),
    onStateChange: (st) => {
      aftertalkHost?.syncTashTalkStatus(st);
      const arapNow = Boolean(st?.arapPortOpen);
      const tashNow = Boolean(st?.tashtalkPortOpen);
      if (arapNow !== prevArapPortOpen || tashNow !== prevTashTalkPortOpen) {
        prevArapPortOpen = arapNow;
        prevTashTalkPortOpen = tashNow;
        scheduleDiscoveryRefresh('webserial');
      }
      updateSerialTrayIndicator();
      if (isSerialPopoverOpen) renderSerialPopover();
      if (isNetworkPopoverOpen) renderNetworkPopover();
    },
  });
  function openMountedVolumeInFinder(mountOrPath) {
    if (!aftertalkHost) return false;
    const rec = typeof mountOrPath === 'string'
      ? (yorefs?.listMounts()?.find((m) => m.path === mountOrPath) || { path: mountOrPath })
      : (mountOrPath || {});
    const mountPath = rec.path || '';
    const creds = mountPath && yorefs?.getMountCredentials
      ? yorefs.getMountCredentials(mountPath)
      : { username: '', password: '', isGuest: true };
    const host = rec.server || rec.address || '';
    const volume = rec.volume || (mountPath ? mountPath.split('/').filter(Boolean).pop() : '') || '';
    const ok = aftertalkHost.openMountedVolume({
      host,
      volume,
      user: creds.isGuest ? '' : creds.username,
      password: creds.isGuest ? '' : creds.password,
      mountPoint: mountPath,
    });
    wm.focus('aftertalk');
    return ok;
  }

  function openVolumeContextMenu(mountRecord, clientX, clientY) {
    if (!desktopContextMenuEl || !mountRecord) return;
    closeAllTrayPopups();
    desktopContextMenuEl.innerHTML = '';
    desktopContextMenuEl.dataset.mountPath = mountRecord.path;

    const addAction = ({ id, label, bold = false, onClick }) => {
      const row = document.createElement('button');
      row.type = 'button';
      row.className = 'tray-menu-item';
      row.setAttribute('role', 'menuitem');
      row.dataset.action = id;
      const checkSpan = document.createElement('span');
      checkSpan.className = 'tray-menu-check';
      const labelSpan = document.createElement('span');
      labelSpan.className = 'tray-menu-label';
      labelSpan.textContent = label;
      if (bold) labelSpan.style.fontWeight = '700';
      row.appendChild(checkSpan);
      row.appendChild(labelSpan);
      row.addEventListener('click', (e) => {
        e.stopPropagation();
        closeDesktopContextMenu();
        void onClick();
      });
      desktopContextMenuEl.appendChild(row);
    };

    addAction({
      id: 'open',
      label: 'Open',
      bold: true,
      onClick: () => openMountedVolumeInFinder(mountRecord),
    });
    addAction({
      id: 'open-terminal',
      label: 'Open in Terminal',
      onClick: async () => {
        const term = await openTerminalWindow();
        await term?.openAtPath(mountRecord.path);
      },
    });
    const sep = document.createElement('div');
    sep.className = 'tray-menu-sep';
    sep.setAttribute('role', 'separator');
    desktopContextMenuEl.appendChild(sep);
    addAction({
      id: 'eject',
      label: 'Eject',
      onClick: async () => {
        await yorefs?.unmount(mountRecord.path);
      },
    });

    desktopContextMenuEl.classList.remove('hidden');
    const menuRect = desktopContextMenuEl.getBoundingClientRect();
    const maxLeft = Math.max(6, window.innerWidth - menuRect.width - 6);
    const maxTop = Math.max(6, window.innerHeight - 40 - menuRect.height);
    const left = Math.max(6, Math.min(maxLeft, Math.round(clientX)));
    const top = Math.max(6, Math.min(maxTop, Math.round(clientY)));
    desktopContextMenuEl.style.left = `${left}px`;
    desktopContextMenuEl.style.top = `${top}px`;
    isDesktopContextMenuOpen = true;
  }

  aftertalkHost = await startAfterTalkHost({
    canvas: aftertalkCanvas,
    container: stageEl,
    wasmUrl: './AfterTalkGUI.wasm',
    assetRoot: './assets/',
    lanMode: true,
    autoStartP2P: !noP2P,
    transparent: true,
    persistence,
    vnetRouter,
    p2pBridge,
    webSerial,
    onEthTx: (frame) => ethSwitch.send('aftertalk', frame),
    onPrintJobReceived: (meta, bytes) => {
      void printManager.handlePrintJob(meta, bytes);
    },
    onPrintJobOpen: (jobID, opts) => {
      printManager.openJob(jobID, opts);
    },
    onYoreFSMount: async (reqId, req) => {
      if (!yorefs) {
        aftertalkHost?.completeYoreFSMount(reqId, false, 'YoreFS is not initialized.');
        return;
      }
      try {
        const rec = await mountAFPVolume(yorefs, {
          callMCPTool: (name, args, opts) => aftertalkHost.callMCPTool(name, args, opts),
          server: req.server,
          serverName: req.serverName || '',
          volume: req.volume,
          username: req.username || '',
          password: req.password || '',
          isGuest: req.isGuest !== false,
          readOnly: Boolean(req.readOnly),
        });
        aftertalkHost?.completeYoreFSMount(reqId, true, `Mounted "${rec.volume}" at ${rec.path}`);
        if (req.reveal) {
          openMountedVolumeInFinder(rec);
        }
      } catch (err) {
        aftertalkHost?.completeYoreFSMount(reqId, false, String(err?.message || err));
      }
    },
    onYoreFSUnmount: async (mountPath) => {
      if (!yorefs) return;
      await yorefs.unmount(mountPath);
    },
    onYoreFSReveal: (mountPath) => {
      openMountedVolumeInFinder(mountPath);
    },
    onStatus: setBootStatus,
    isFocused: () => wm.activeId === 'aftertalk',
    onFocusRequest: () => {
      closeAllTrayPopups();
      wm.focus('aftertalk');
    },
  });
  persistence.setBeforeFlush(() => aftertalkHost?.flushPersistence());
  aftertalkHost.syncTashTalkStatus(webSerial.getStatus());
  aftertalkHost.setSystemDarkMode(currentTheme === 'dark');
  ethSwitch.attach('aftertalk', (frame) => aftertalkHost.receiveEthernet(frame));

  // Initialize YoreFS sharing AfterTalk's persisted WASI VFS + `/Volumes/` AFP mount table.
  yorefs = new YoreFS({
    rootBackend: createWasiVfsBackend(aftertalkHost.wasi),
    home: '/home/aftertalk',
    onMountChange: (mounts) => {
      aftertalkHost?.syncYoreFSMounts(mounts);
      syncMountedVolumeIcons(mounts);
    },
  });
  aftertalkHost.syncYoreFSMounts(yorefs.listMounts());

  renderTaskbarWindows();
  updateNetworkTrayIndicator();
  updateSerialTrayIndicator();

  // Save PRAM snapshot from any running emulator (256 bytes, fast & safe).
  async function persistAllEmulatorPram() {
    for (const [machineId, rec] of machines.entries()) {
      try {
        const pram = rec.host?.getPramBytes?.();
        if (pram && pram.byteLength > 0) {
          await persistence.setMeta(`pram:${machineId}`, new Uint8Array(pram));
        }
      } catch {}
    }
  }

  async function stopSessionForHandoff() {
    if (shuttingDown) return;
    shuttingDown = true;
    clearInterval(networkIndicatorInterval);
    clearInterval(discoveryPollInterval);
    clearTimeout(discoveryRefreshDebounceTimer);
    discoveryRefreshDebounceTimer = null;
    closeAllTrayPopups();

    await persistAllEmulatorPram();

    // Stop all running Classic Mac emulators cleanly
    for (const [machineId, rec] of Array.from(machines.entries())) {
      machines.delete(machineId);
      rec.detachSwitch?.();
      try { await rec.host?.destroy(); } catch {}
      wm.unregister(`machine-${machineId}`);
      rec.winEl.remove();
    }

    // Stop Ghostty Terminal & unmount live AFP volumes cleanly
    closeTerminalWindow();
    try { await yorefs?.unmountAll(); } catch {}

    // Flush WASM UserDefaults + stop P2P (sends BroadcastChannel 'bye') + close bridges
    closeTerminalWindow();
    try { await yorefs?.unmountAll(); } catch {}
    try { aftertalkHost?.shutdownForHandoff(); } catch {}
    try { p2pBridge.stop(); } catch {}
    try { vnetRouter.disableWisp(); } catch {}
    try { await webSerial?.closeAll(); } catch {}

    // Commit every dirty VFS file to IndexedDB before releasing the Web Lock
    await persistence.flush();
    await persistence.close();
  }

  async function resetDemoPersistence({ reload = false } = {}) {
    shuttingDown = true;
    clearInterval(networkIndicatorInterval);
    clearInterval(discoveryPollInterval);
    clearTimeout(discoveryRefreshDebounceTimer);
    discoveryRefreshDebounceTimer = null;
    closeAllTrayPopups();
    for (const [machineId, rec] of Array.from(machines.entries())) {
      machines.delete(machineId);
      rec.detachSwitch?.();
      try { await rec.host?.destroy(); } catch {}
      wm.unregister(`machine-${machineId}`);
      rec.winEl.remove();
    }
    closeTerminalWindow();
    try { await yorefs?.unmountAll(); } catch {}
    try { aftertalkHost?.shutdownForHandoff(); } catch {}
    try { p2pBridge.stop(); } catch {}
    try { vnetRouter.disableWisp(); } catch {}
    try { await webSerial?.closeAll(); } catch {}
    await persistence.reset();
    await profileOwnership.release();
    if (reload) {
      location.reload();
    }
  }

  profileOwnership.setPageCacheFlush(async () => {
    await persistAllEmulatorPram();
    await persistence.flush();
  });
  profileOwnership(stopSessionForHandoff);

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden' && !shuttingDown) {
      void persistAllEmulatorPram().then(() => persistence.flush());
    }
  });
  window.addEventListener('pagehide', () => {
    if (!shuttingDown) {
      void persistAllEmulatorPram().then(() => persistence.flush());
    }
    p2pBridge.stop();
  });

  // File drag & drop straight onto AfterTalk window
  const dropHint = document.getElementById('drop-overlay');
  let dragDepth = 0;
  window.addEventListener('dragenter', (e) => {
    e.preventDefault();
    dragDepth++;
    dropHint?.classList.add('visible');
  });
  window.addEventListener('dragover', (e) => e.preventDefault());
  window.addEventListener('dragleave', (e) => {
    e.preventDefault();
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) dropHint?.classList.remove('visible');
  });
  window.addEventListener('drop', async (e) => {
    e.preventDefault();
    dragDepth = 0;
    dropHint?.classList.remove('visible');
    const files = e.dataTransfer?.files;
    if (!files?.length) return;
    wm.focus('aftertalk');
    for (const file of files) {
      const buf = new Uint8Array(await file.arrayBuffer());
      aftertalkHost.dropFile(file.name, buf);
    }
  });

  // 2. Classic Mac Emulator Window Launcher
  async function launchMachine(machineId) {
    const spec = manifest.machines.find((m) => m.id === machineId);
    if (!spec) throw new Error(`Unknown machine id: ${machineId}`);

    if (machines.has(machineId)) {
      wm.focus(`machine-${machineId}`);
      return machines.get(machineId);
    }

    const winId = `machine-${machineId}`;
    const winEl = document.createElement('div');
    winEl.className = 'mac-window machine-window';
    winEl.id = `window-${machineId}`;
    winEl.dataset.machineId = machineId;

    const macW = spec.screenWidth || 640;
    const macH = spec.screenHeight || 480;
    const offsetIdx = machines.size;
    const rightGutter = 104;
    const idealLeft = 692 + offsetIdx * 28;
    const defaultLeft = Math.min(
      Math.max(24, stageEl.clientWidth - (macW + 4) - rightGutter),
      idealLeft,
    );
    const defaultTop = 18 + offsetIdx * 28;
    winEl.style.left = `${defaultLeft}px`;
    winEl.style.top = `${defaultTop}px`;
    winEl.style.width = `${macW + 4}px`;

    winEl.innerHTML = `
      <div class="mac-titlebar">
        <button class="mac-close-box" title="Power Off ${spec.name}" aria-label="Power Off"></button>
        <div class="mac-title-stripes"></div>
        <span class="mac-title-text">${spec.name}</span>
        <div class="mac-title-stripes"></div>
        <span class="mac-led" title="EtherTalk LAN Activity"></span>
      </div>
      <div class="mac-window-body machine-body" style="width:${macW}px;height:${macH}px;">
        <canvas class="machine-canvas" width="${macW}" height="${macH}" tabindex="0"></canvas>
        <div class="machine-boot-cover">
          <div class="machine-boot-box">
            <img src="${spec.icon}" alt="" width="32" height="32" />
            <div class="machine-boot-title">Starting ${spec.name}…</div>
            <div class="machine-boot-sub">Loading ROM &amp; disk image…</div>
          </div>
        </div>
      </div>
      <div class="mac-status-strip">
        <span class="machine-hw-label">${spec.subtitle}</span>
        <span class="machine-net-label">EtherTalk: initializing…</span>
      </div>
    `;

    stageEl.appendChild(winEl);
    const canvas = winEl.querySelector('.machine-canvas');
    const bootCover = winEl.querySelector('.machine-boot-cover');
    const bootSub = winEl.querySelector('.machine-boot-sub');
    const netLabel = winEl.querySelector('.machine-net-label');
    const ledEl = winEl.querySelector('.mac-led');

    const record = {
      spec,
      winEl,
      canvas,
      host: null,
      detachSwitch: null,
      state: 'loading',
      error: null,
    };
    machines.set(machineId, record);

    const pulseLed = () => {
      ledEl.classList.add('active');
      clearTimeout(record._ledTimer);
      record._ledTimer = setTimeout(() => ledEl.classList.remove('active'), 140);
    };

    const stopThisMachine = async () => {
      if (!machines.has(machineId)) return;
      try {
        const pram = record.host?.getPramBytes?.();
        if (pram && pram.byteLength > 0) {
          await persistence.setMeta(`pram:${machineId}`, new Uint8Array(pram));
        }
      } catch {}
      machines.delete(machineId);
      record.detachSwitch?.();
      try { await record.host?.destroy(); } catch {}
      wm.unregister(winId);
      winEl.remove();
      updateIconStates();
      renderTaskbarWindows();
    };

    wm.register(winId, winEl, { onClose: stopThisMachine });
    wm.focus(winId);
    updateIconStates();
    renderTaskbarWindows();

    try {
      const progressCb = (label, loaded, total) => {
        if (!bootSub) return;
        const pct = total > 0 ? Math.min(100, Math.round((loaded / total) * 100)) : 0;
        const mb = (loaded / 1048576).toFixed(1);
        bootSub.textContent = `Loading ${label} (${mb} MB, ${pct}%)…`;
      };

      const romUrl = `${assetBase}${spec.assets.rom}`;
      const diskUrl = `${assetBase}${spec.assets.disk}`;
      const engineUrl = `${assetBase}${spec.assets.engineJs}`;
      const romLabel = spec.romLabel || `${spec.name} ROM`;

      const [romBytes, diskBytes] = await Promise.all([
        fetchBinaryWithProgress(romUrl, romLabel, progressCb),
        fetchBinaryWithProgress(diskUrl, `${spec.name} HD`, progressCb),
      ]);

      // Optional extra ROMs (e.g. se30-video.rom for Snow Macintosh SE/30)
      const extraRoms = [];
      for (const extraRom of spec.assets.extraRoms || []) {
        const bytes = await fetchBinaryWithProgress(`${assetBase}${extraRom.path}`, extraRom.name);
        extraRoms.push({ name: extraRom.name, bytes });
      }

      // Restore persisted PRAM if available; otherwise load optional pre-seeded PRAM image
      let pramBytes = null;
      const savedPram = await persistence.getMeta(`pram:${machineId}`);
      if (savedPram && savedPram.byteLength > 0) {
        pramBytes = savedPram instanceof Uint8Array ? savedPram : new Uint8Array(savedPram);
      } else if (spec.assets.pram) {
        pramBytes = await fetchBinaryWithProgress(`${assetBase}${spec.assets.pram}`, `${spec.name} PRAM`);
      }

      // Optional extra disks (e.g. Infinite-HD.dsk if staged)
      const extraDisks = [];
      for (const extra of spec.assets.extraDisks || []) {
        try {
          const bytes = await fetchBinaryWithProgress(`${assetBase}${extra.path}`, extra.path);
          extraDisks.push({ name: extra.name, bytes });
        } catch (err) {
          if (!extra.optional) throw err;
        }
      }

      // Optional floppies (e.g. Snow floppy images)
      const floppies = [];
      for (const fl of spec.assets.floppies || []) {
        try {
          const bytes = await fetchBinaryWithProgress(`${assetBase}${fl.path}`, fl.name);
          floppies.push({ name: fl.name, bytes });
        } catch (err) {
          if (!fl.optional) throw err;
        }
      }

      if (!machines.has(machineId)) return null; // closed while loading

      if (bootSub) bootSub.textContent = 'Booting Classic Mac OS over EtherTalk Phase 2…';
      record.state = 'booting';

      const portId = machineId;
      const commonCallbacks = {
        isFocused: () => wm.activeId === winId,
        onVideoOpen: () => {
          record.state = 'running';
          bootCover?.classList.add('hidden');
        },
        onEtherInit: (mac) => {
          if (netLabel) netLabel.textContent = `EtherTalk MAC ${mac}`;
          aftertalkHost?.triggerNBPRefresh();
        },
        onNetSend: (frame) => {
          pulseLed();
          ethSwitch.send(portId, frame);
        },
        onError: (err) => {
          record.state = 'error';
          record.error = String(err?.message || err);
          if (bootSub) bootSub.textContent = `Error: ${record.error}`;
          bootCover?.classList.remove('hidden');
        },
        onExit: () => {
          record.state = 'exited';
        },
      };

      const host =
        spec.emulator === 'snow'
          ? await startSnowMachine({
              engineUrl,
              canvas,
              romBytes,
              extraRoms,
              pramBytes,
              diskBytes,
              extraDisks,
              floppies,
              gestaltId: typeof spec.gestaltId === 'number' ? spec.gestaltId : 9,
              ramsize: spec.ramBytes || 8 * 1024 * 1024,
              ethernetScsiId: typeof spec.ethernetScsiId === 'number' ? spec.ethernetScsiId : 3,
              screenW: macW,
              screenH: macH,
              etherSeedValue: typeof spec.etherSeed === 'number' ? spec.etherSeed : undefined,
              ...commonCallbacks,
            })
          : await startBasiliskMachine({
              emulatorType: spec.emulator === 'sheepshaver' ? 'sheepshaver' : 'basiliskii',
              engineUrl,
              canvas,
              romBytes,
              pramBytes,
              diskBytes,
              extraDisks,
              ramsize: spec.ramBytes || 16 * 1024 * 1024,
              modelid: typeof spec.modelid === 'number' ? spec.modelid : null,
              cpu: typeof spec.cpu === 'number' ? spec.cpu : null,
              screenW: macW,
              screenH: macH,
              appletalk: spec.appletalk !== false,
              etherSeedValue: typeof spec.etherSeed === 'number' ? spec.etherSeed : undefined,
              ...commonCallbacks,
            });

      record.host = host;
      record.detachSwitch = ethSwitch.attach(portId, (frame) => {
        pulseLed();
        host.receiveEthernet(frame);
      });
      return record;
    } catch (err) {
      record.state = 'error';
      record.error = String(err?.message || err);
      if (bootSub) bootSub.textContent = `Could not boot ${spec.name}: ${record.error}`;
      console.error(`[AfterTalk Demo] Failed to boot ${machineId}:`, err);
      return record;
    }
  }

  // 2b. Ghostty Terminal Desktop App Window
  function closeTerminalWindow() {
    if (!terminalState) return;
    const st = terminalState;
    terminalState = null;
    try { st.host?.dispose(); } catch {}
    wm.unregister('terminal');
    st.winEl.remove();
    updateIconStates();
    renderTaskbarWindows();
  }

  async function openTerminalWindow() {
    if (terminalState?.host) {
      wm.focus('terminal');
      terminalState.host.focus();
      return terminalState.host;
    }
    if (terminalOpeningPromise) {
      return terminalOpeningPromise;
    }

    terminalOpeningPromise = (async () => {
      const winEl = document.createElement('div');
      winEl.className = 'mac-window terminal-window';
      winEl.id = 'window-terminal';

      const winW = Math.min(720, Math.max(520, stageEl.clientWidth - 160));
      const winH = Math.min(430, Math.max(300, stageEl.clientHeight - 100));
      const defaultLeft = Math.max(24, Math.min(stageEl.clientWidth - winW - 116, 76));
      const defaultTop = Math.max(24, Math.min(stageEl.clientHeight - winH - 24, 92));
      winEl.style.left = `${defaultLeft}px`;
      winEl.style.top = `${defaultTop}px`;
      winEl.style.width = `${winW}px`;
      winEl.style.height = `${winH}px`;

      winEl.innerHTML = `
        <div class="mac-titlebar">
          <button class="mac-close-box" title="Close Terminal" aria-label="Close Terminal"></button>
          <div class="mac-title-stripes"></div>
          <span class="mac-title-text">Terminal</span>
          <div class="mac-title-stripes"></div>
        </div>
        <div class="mac-window-body terminal-body">
          <div class="terminal-surface" tabindex="0" aria-label="AfterTalk Ghostty Terminal"></div>
          <div class="mac-resize-handle" title="Resize Terminal"></div>
        </div>
      `;

      stageEl.appendChild(winEl);
      const surfaceEl = winEl.querySelector('.terminal-surface');
      const resizeHandle = winEl.querySelector('.mac-resize-handle');

      terminalState = { winEl, host: null };
      wm.register('terminal', winEl, { onClose: closeTerminalWindow });
      wm.focus('terminal');
      renderTaskbarWindows();

      // Resizable Platinum grow-box handle
      if (resizeHandle) {
        let resizing = false;
        let startX = 0;
        let startY = 0;
        let origW = 0;
        let origH = 0;

        resizeHandle.addEventListener('pointerdown', (e) => {
          if (e.button !== 0) return;
          e.stopPropagation();
          e.preventDefault();
          wm.focus('terminal');
          resizing = true;
          startX = e.clientX;
          startY = e.clientY;
          origW = winEl.offsetWidth;
          origH = winEl.offsetHeight;
          resizeHandle.setPointerCapture?.(e.pointerId);
        });
        resizeHandle.addEventListener('pointermove', (e) => {
          if (!resizing) return;
          const maxW = Math.max(440, stageEl.clientWidth - winEl.offsetLeft - 8);
          const maxH = Math.max(240, stageEl.clientHeight - winEl.offsetTop - 8);
          const nextW = Math.max(440, Math.min(maxW, origW + (e.clientX - startX)));
          const nextH = Math.max(240, Math.min(maxH, origH + (e.clientY - startY)));
          winEl.style.width = `${nextW}px`;
          winEl.style.height = `${nextH}px`;
          terminalState?.host?.fit();
        });
        const endResize = () => {
          if (!resizing) return;
          resizing = false;
          terminalState?.host?.fit();
        };
        resizeHandle.addEventListener('pointerup', endResize);
        resizeHandle.addEventListener('pointercancel', endResize);
      }

      surfaceEl.addEventListener('pointerdown', () => {
        wm.focus('terminal');
        terminalState?.host?.focus();
      });

      try {
        const host = await createGhosttyTerminalHost({
          surfaceEl,
          yorefs,
          callMCPTool: (name, args, opts) => aftertalkHost.callMCPTool(name, args, opts),
          getStatus: () => aftertalkHost?.getStatus() || null,
          getSwitchSnapshot: () => ethSwitch.snapshot(),
          getVNetSnapshot: () => vnetRouter.snapshot(),
          isDark: currentTheme === 'dark',
        });
        if (!terminalState || terminalState.winEl !== winEl) {
          host.dispose();
          return null;
        }
        terminalState.host = host;
        host.focus();
        updateIconStates();
        return host;
      } catch (err) {
        console.error('[AfterTalk Demo] Failed to initialize Ghostty Terminal:', err);
        closeTerminalWindow();
        throw err;
      }
    })();

    try {
      return await terminalOpeningPromise;
    } finally {
      terminalOpeningPromise = null;
    }
  }

  // 3. Classic Mac Desktop Icons (right side of Platinum desktop)
  const iconButtons = new Map();

  function addDesktopIcon({ id, label, subtitle, iconUrl, darkIconUrl, pixelated, onSelect, onOpen }) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'desktop-icon';
    btn.dataset.iconId = id;
    btn.title = subtitle || label;

    const art = document.createElement('span');
    art.className = 'desktop-icon-art';
    const img = document.createElement('img');
    img.src = (currentTheme === 'dark' && darkIconUrl) ? darkIconUrl : iconUrl;
    img.alt = '';
    img.width = 48;
    img.height = 48;
    if (darkIconUrl) {
      img.dataset.lightSrc = iconUrl;
      img.dataset.darkSrc = darkIconUrl;
    }
    if (pixelated) img.classList.add('is-pixelated');
    art.appendChild(img);

    const lbl = document.createElement('span');
    lbl.className = 'desktop-icon-label';
    lbl.textContent = label;

    btn.appendChild(art);
    btn.appendChild(lbl);
    btn.addEventListener('click', (e) => {
      e.stopPropagation();
      closeAllTrayPopups();
      for (const el of iconsEl.querySelectorAll('.desktop-icon')) {
        el.classList.toggle('selected', el === btn);
      }
      onSelect?.();
    });
    btn.addEventListener('dblclick', (e) => {
      e.stopPropagation();
      closeAllTrayPopups();
      onOpen();
    });
    btn.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        closeAllTrayPopups();
        onOpen();
      }
    });
    iconsEl.appendChild(btn);
    iconButtons.set(id, btn);
  }

  function updateIconStates() {
    for (const spec of manifest.machines) {
      const btn = iconButtons.get(spec.id);
      if (btn) btn.classList.toggle('running', machines.has(spec.id));
    }
  }

  stageEl.addEventListener('click', (e) => {
    if (e.target === stageEl) {
      for (const el of iconsEl.querySelectorAll('.desktop-icon')) {
        el.classList.remove('selected');
      }
    }
  });

  addDesktopIcon({
    id: 'aftertalk',
    label: 'AfterTalk',
    subtitle: 'Double-click to open or focus AfterTalk Chooser',
    iconUrl: './assets/Icons/app-icon.png',
    darkIconUrl: './assets/Icons/app-icon-dark.png',
    pixelated: false,
    onOpen: () => {
      aftertalkHost?.openChooser();
      wm.focus('aftertalk');
    },
  });

  addDesktopIcon({
    id: 'terminal',
    label: 'Terminal',
    subtitle: "Double-click to open Ghostty Terminal with live 'aft' CLI & YoreFS mounts",
    iconUrl: './terminal-32.png',
    pixelated: true,
    onSelect: () => {
      if (terminalState) wm.focus('terminal');
    },
    onOpen: () => void openTerminalWindow(),
  });

  for (const spec of manifest.machines) {
    addDesktopIcon({
      id: spec.id,
      label: spec.name,
      subtitle: `Double-click to boot ${spec.name} (${spec.subtitle}) on virtual AppleTalk LAN`,
      iconUrl: spec.icon,
      pixelated: spec.pixelatedIcon !== false,
      onSelect: () => {
        if (machines.has(spec.id)) {
          wm.focus(`machine-${spec.id}`);
        }
      },
      onOpen: () => void launchMachine(spec.id),
    });
  }

  // Dynamic Classic Mac desktop icons for mounted YoreFS / AFP volumes (`/Volumes/<VolumeName>`).
  const mountedVolumeIcons = new Map(); // mountPath -> { btn: HTMLButtonElement, mount: object }

  syncMountedVolumeIcons = (mounts) => {
    const activePaths = new Set((mounts || []).map((m) => m.path));

    // Remove icons for unmounted volumes
    for (const [mountPath, rec] of Array.from(mountedVolumeIcons.entries())) {
      if (!activePaths.has(mountPath)) {
        rec.btn.remove();
        mountedVolumeIcons.delete(mountPath);
        iconButtons.delete(`mount:${mountPath}`);
        if (isDesktopContextMenuOpen && desktopContextMenuEl?.dataset.mountPath === mountPath) {
          closeDesktopContextMenu();
        }
      }
    }

    // Add or update icons for currently mounted volumes
    for (const m of mounts || []) {
      const existing = mountedVolumeIcons.get(m.path);
      const label = m.volume || m.path.split('/').filter(Boolean).pop() || 'Volume';
      const sourceDesc = m.server ? `afp://${m.server}/${label}` : m.path;
      const modeDesc = m.readOnly ? 'read-only' : 'read/write';
      const tooltip = `${sourceDesc} (${modeDesc}) — Double-click to open in AfterTalk Finder`;

      if (existing) {
        existing.mount = m;
        existing.btn.title = tooltip;
        const lbl = existing.btn.querySelector('.desktop-icon-label');
        if (lbl) lbl.textContent = label;
        continue;
      }

      const iconId = `mount:${m.path}`;
      const holder = { btn: null, mount: m };
      addDesktopIcon({
        id: iconId,
        label,
        subtitle: tooltip,
        iconUrl: './assets/Icons/volume_32.png',
        pixelated: true,
        onOpen: () => {
          openMountedVolumeInFinder(holder.mount);
        },
      });
      const btn = iconButtons.get(iconId);
      if (btn) {
        holder.btn = btn;
        btn.classList.add('desktop-volume-icon');
        btn.dataset.mountPath = m.path;
        btn.addEventListener('contextmenu', (e) => {
          e.preventDefault();
          e.stopPropagation();
          for (const el of iconsEl.querySelectorAll('.desktop-icon')) {
            el.classList.toggle('selected', el === btn);
          }
          openVolumeContextMenu(holder.mount, e.clientX, e.clientY);
        });
        mountedVolumeIcons.set(m.path, holder);
      }
    }
  };
  syncMountedVolumeIcons(yorefs.listMounts());

  // Hide boot splash once AfterTalk is live
  bootOverlay?.classList.add('hidden');

  // Auto-boot any Classic Mac marked `autoStart: true` once AfterTalk's EtherTalk LAN node
  // finishes AARP address acquisition (honor `?noautoboot=1` for debugging).
  const noAutoBoot = /^(1|true|yes)$/i.test(
    new URLSearchParams(location.search).get('noautoboot') || '',
  );
  const autoStartMachines = manifest.machines.filter((m) => m.autoStart === true);
  if (!noAutoBoot && autoStartMachines.length > 0) {
    (async () => {
      const deadline = performance.now() + 8000;
      while (performance.now() < deadline) {
        const st = aftertalkHost?.getStatus();
        if (st?.nodeAddress && st?.serverRunning) break;
        await new Promise((r) => setTimeout(r, 150));
      }
      for (const spec of autoStartMachines) {
        if (!machines.has(spec.id)) {
          void launchMachine(spec.id);
        }
      }
    })();
  }

  // 4. Public automation & developer API
  window.afterTalkDemo = {
    isReady: true,
    crossOriginIsolated: Boolean(window.crossOriginIsolated),
    manifest,
    assetBase,
    launchMachine,
    async stopMachine(machineId) {
      const rec = machines.get(machineId);
      if (!rec) return;
      machines.delete(machineId);
      rec.detachSwitch?.();
      await rec.host?.destroy();
      wm.unregister(`machine-${machineId}`);
      rec.winEl.remove();
      updateIconStates();
      renderTaskbarWindows();
    },
    focusWindow(id) {
      wm.focus(id);
    },
    getTheme() {
      return currentTheme;
    },
    openTrayMenu,
    closeTrayMenu,
    openNetworkPopover,
    closeNetworkPopover,
    openSerialPopover,
    closeSerialPopover,
    getTrayMenu() {
      return aftertalkHost?.getTrayMenu() || { tooltip: 'AfterTalk', items: [] };
    },
    invokeTrayItem(id) {
      return aftertalkHost?.invokeTrayItem(id) || false;
    },
    getAfterTalkStats() {
      return aftertalkHost?.getStats() || null;
    },
    getAnaAudioStats() {
      return aftertalkHost?.getAnaAudioStats() || null;
    },
    getAfterTalkStatus() {
      return aftertalkHost?.getStatus() || null;
    },
    getFSBridge() {
      return aftertalkHost?.fsBridge || null;
    },
    createVirtualDirectoryHandle(name, initialTree) {
      return aftertalkHost?.createVirtualDirectoryHandle(name, initialTree);
    },
    getAfterTalkWindowRects() {
      return aftertalkHost?.getWindowRects() || [];
    },
    afterTalkHitTest(x, y) {
      return aftertalkHost?.hitTest(x, y) || false;
    },
    openAfterTalkChooser() {
      aftertalkHost?.openChooser();
      wm.focus('aftertalk');
    },
    openAfterTalkPrinters() {
      aftertalkHost?.openPrinters();
      wm.focus('aftertalk');
    },
    openMountedVolume(opts) {
      if (typeof opts === 'string') {
        return openMountedVolumeInFinder(opts);
      }
      const ok = aftertalkHost?.openMountedVolume(opts || {}) || false;
      wm.focus('aftertalk');
      return ok;
    },
    openTerminal: openTerminalWindow,
    closeTerminal: closeTerminalWindow,
    getTerminal() {
      return terminalState?.host || null;
    },
    get yorefs() {
      return yorefs;
    },
    mountAFPVolume(opts) {
      return mountAFPVolume(yorefs, {
        ...opts,
        callMCPTool: (name, args, o) => aftertalkHost.callMCPTool(name, args, o),
      });
    },
    getPrintJobs() {
      return printManager.getJobsSummary();
    },
    getPrintJobPDFBase64(jobID) {
      return printManager.getJobPDFBase64(jobID);
    },
    openPrintJob(jobID, opts) {
      return printManager.openJob(jobID, opts);
    },
    hasGhostscriptWorkerStarted() {
      return printManager.hasWorkerStarted();
    },
    openMCPActivity() {
      aftertalkHost?.openMCPActivity();
      wm.focus('aftertalk');
    },
    getWebMCP() {
      return aftertalkHost?.webmcp || window.aftertalkMCP || null;
    },
    openARAPSettings() {
      aftertalkHost?.openARAPSettings();
      wm.focus('aftertalk');
    },
    webSerial: {
      isSupported: () => webSerial.isSupported(),
      getStatus: () => webSerial.getStatus(),
      openArap: (opts) => webSerial.openArap(opts),
      closeArap: (reason) => webSerial.closeArap(reason),
      openTashTalk: (opts) => webSerial.openTashTalk(opts),
      closeTashTalk: (reason) => webSerial.closeTashTalk(reason),
      closeAll: () => webSerial.closeAll(),
    },
    triggerNBPRefresh() {
      aftertalkHost?.triggerNBPRefresh();
    },
    serviceAction(serviceName, start = true, openWindow = 0) {
      return aftertalkHost?.serviceAction(serviceName, start, openWindow) || false;
    },
    getVNetSnapshot() {
      return vnetRouter.snapshot();
    },
    vnet: vnetRouter,
    wisp: {
      presets: WISP_PRESETS,
      enable: (opts) => {
        const normalized = typeof opts === 'string' ? { url: opts } : { ...(opts || {}) };
        const prevOnStateChange = normalized.onStateChange;
        normalized.onStateChange = (state) => {
          prevOnStateChange?.(state);
          onWispStateChange();
        };
        const status = vnetRouter.enableWisp(normalized);
        onWispStateChange();
        return status;
      },
      disable: () => {
        vnetRouter.disableWisp();
        onWispStateChange();
      },
      status: () => vnetRouter.wispStatus(),
    },
    getP2PSnapshot() {
      return p2pBridge.snapshot();
    },
    p2p: {
      start: (cfg) => p2pBridge.start(cfg),
      stop: () => p2pBridge.stop(),
      updateConfig: (cfg) => p2pBridge.updateConfig(cfg),
      handleAction: (action) => p2pBridge.handleAction(action),
      requestDirectoryPeer: (peerID, note = '') => aftertalkHost?.requestP2PDirectoryPeer(peerID, note) || false,
      publishPresence: () => p2pBridge.publishPresenceIfVisible(),
      createWebRTCOffer: (timeoutMs) => p2pBridge.createWebRTCOffer(timeoutMs),
      acceptWebRTCSignal: (code, timeoutMs) => p2pBridge.acceptWebRTCSignal(code, timeoutMs),
      snapshot: () => p2pBridge.snapshot(),
      identity: {
        peerID: p2pIdentity.peerID,
        encryptionPublicKeyHex: p2pIdentity.encryptionPublicKeyHex,
        peerCode: p2pIdentity.peerCode,
        fingerprint: p2pIdentity.fingerprint,
        defaultVirtualNetwork: p2pIdentity.defaultVirtualNetwork,
      },
    },
    getSwitchSnapshot() {
      return {
        ...ethSwitch.snapshot(),
        recentFrames: recentFrames.slice(-60),
      };
    },
    getProfileInfo() {
      return {
        ...(window.afterTalkProfile || {}),
        profileId: profileConfig.profileId,
        lockName: profileConfig.lockName,
        dbName: profileConfig.dbName,
        ephemeral: profileConfig.ephemeral,
        backendKind: persistence.backendKind,
        persistenceStats: { ...persistence.stats },
      };
    },
    getVfsPaths() {
      return aftertalkHost?.getVfsPaths?.() || [];
    },
    async flushPersistence() {
      await persistAllEmulatorPram();
      await persistence.flush();
      return { ...persistence.stats };
    },
    async resetPersistence(opts = {}) {
      await resetDemoPersistence(opts);
    },
    setAppearanceMode(mode) {
      aftertalkHost?.setAppearanceMode(mode);
    },
    getMachine(machineId) {
      const rec = machines.get(machineId);
      if (!rec) return null;
      return {
        state: rec.state,
        error: rec.error,
        stats: rec.host?.getStats() || null,
        sendMouseMove: (x, y) => rec.host?.sendMouseMove(x, y),
        sendMouseButton: (down, x, y) => rec.host?.sendMouseButton(down, x, y),
        sendKey: (code, down) => rec.host?.sendKey(code, down),
        getDiskBytes: () => rec.host?.getDiskBytes?.() || null,
        getPramBytes: () => rec.host?.getPramBytes?.() || null,
      };
    },
  };
}

// Auto-boot only when imported directly without `boot.js` calling `bootDesktop(...)`.
if (!window.__AFTERTALK_BOOT_JS__) {
  bootDesktop().catch((err) => {
    console.error('[AfterTalk Virtual LAN Demo Error]', err);
    const title = document.getElementById('boot-title');
    const status = document.getElementById('boot-status');
    if (title) title.textContent = 'AfterTalk Demo Failed to Start';
    if (status) status.textContent = String(err?.message || err);
  });
}
