// desktop.mjs
// Thin browser desktop orchestrator coordinating:
// 1. Real `AfterTalkGUI.wasm` (WebGL2 Dear ImGui + Mac OS 9 Platinum)
// 2. Live Classic Mac OS emulators (`machines/launcher.mjs`)
// 3. Shared pure-JS IEEE 802.1D L2 learning Ethernet switch + Virtual TCP/IP + P2P fabric
// 4. Focused Platinum UI controllers (`ui/window-manager.mjs`, `ui/desktop-icons.mjs`,
//    `ui/tray-menu.mjs`, `ui/network-popover.mjs`, `ui/serial-popover.mjs`).

import { L2EthernetSwitch } from './l2-switch.mjs';
import { VirtualTCPIPRouter } from './vnet/router.mjs';
import { WISP_PRESETS, resolveWispBootConfig } from './vnet/wisp.mjs';
import { BrowserP2PBridge, DEFAULT_ICE_SERVERS } from './p2p-bridge.mjs';
import { defaultBrowserDisplayName, deriveNodeIdentity } from './p2p-crypto.mjs';
import { startAfterTalkHost } from './aftertalk-host.mjs';
import { describeSkippedFiles, readFiles } from './file-drop.js';
import { PrintPDFManager } from './print-pdf-manager.mjs';
import { WebSerialBridge } from './webserial-bridge.mjs';
import { DemoPersistenceStore } from './persistence.mjs';
import { confirmErase, enterBrowserProfile, resolveProfileConfig, showProfileNotice } from './profile-lock.mjs';
import { StorageNotice } from './storage-notice.mjs';
import { resolveLinkOptions } from './link-options.mjs';
import { YoreFS, createWasiVfsBackend, mountAFPVolume } from './yorefs.mjs';
import { createGhosttyTerminalHost } from './terminal-host.mjs';
import { DesktopWindowManager, renderTaskbarWindows } from './ui/window-manager.mjs';
import {
  computeInitialAfterTalkSize,
  computeTerminalWindowRect,
  resolveAutoBootMachineIds,
} from './ui/desktop-layout.mjs';
import { createDesktopIconsController } from './ui/desktop-icons.mjs';
import { createTrayMenuController } from './ui/tray-menu.mjs';
import { createNetworkPopoverController } from './ui/network-popover.mjs';
import { createSerialPopoverController } from './ui/serial-popover.mjs';
import { resolveAssetBase, createMachineLauncher } from './machines/launcher.mjs';

const MAX_RECENT_FRAMES = 200;
const EJECT_FAILED =
  'A program in the Terminal has changes for it that could not be saved. Stop the program, or make room on the volume, and try again.';

/** Shows a message with an OK button. */
function showMessage(title, body) {
  const notice = showProfileNotice(title, body);
  notice.element?.classList.add('is-dimmed'); // The desktop stays visible behind it.
  notice.buttonLabel('OK');
  notice.onRequest(() => notice.close());
}

function showSkippedFiles(skipped, wereDropped) {
  const { title, body } = describeSkippedFiles(skipped, { wereDropped });
  showMessage(title, body);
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

  const storageNotice = new StorageNotice(document.getElementById('storage-banner'));
  const persistence = new DemoPersistenceStore({
    profileConfig,
    onUnsaved: (paths) => storageNotice.showUnsaved(paths),
  });
  if (profileConfig.reset) {
    // Anyone can make a link with `?reset=1`, so it only asks.
    if (await confirmErase()) {
      setBootStatus('Resetting saved AfterTalk demo data...');
      await persistence.reset();
    }
    try {
      const cleaned = new URL(location.href);
      cleaned.searchParams.delete('reset');
      history.replaceState(null, '', cleaned.toString());
    } catch {}
  }
  await persistence.open();
  if (persistence.isUnexpectedlyTemporary) storageNotice.showTemporary();

  const wm = new DesktopWindowManager(stageEl);

  // Recent frame ring buffer for live EtherTalk + TCP/IP telemetry and automated verification.
  let networkPopover = null;
  let serialPopover = null;
  let trayMenu = null;
  let desktopIcons = null;
  let scheduleDiscoveryRefresh = () => {};
  const recentFrames = [];
  const ethSwitch = new L2EthernetSwitch({
    onFrame(info) {
      recentFrames.push({ t: Math.round(performance.now()), ...info });
      if (recentFrames.length > MAX_RECENT_FRAMES) recentFrames.shift();
      networkPopover?.pulseActivity();
    },
    onMirrorFrame(fromPortId, toPortIds, frame) {
      // Passively mirror third-party unicast EtherTalk DDP frames (e.g. System 6.0.8 <-> System 7.5.5)
      // to AfterTalk's Network Map peer-flow observer without altering L2 switch delivery.
      if (
        aftertalkHost
        && fromPortId !== 'aftertalk'
        && !toPortIds.includes('aftertalk')
      ) {
        aftertalkHost.observePeerEthernet(frame);
      }
    },
    onTopologyChange(ev) {
      if (!ev || ev.portId === 'aftertalk' || ev.portId === 'vnet-router') return;
      scheduleDiscoveryRefresh(ev.type);
    },
  });

  // Userspace virtual TCP/IP router (`10.0.2.1/24`, DHCP `10.0.2.100-199`, DNS `aftertalk.internal`)
  const vnetRouter = new VirtualTCPIPRouter({
    gatewayIp: '10.0.2.1',
    dhcpStart: '10.0.2.100',
    dhcpEnd: '10.0.2.199',
  });
  vnetRouter.attachToSwitch(ethSwitch, 'vnet-router');

  // Configure Wisp v1/v2 outbound internet uplink (default `mercury`, or `?wisp=off`/`?nowisp=1`)
  const urlParams = resolveLinkOptions();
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
        onStateChange: () => networkPopover?.onWispStateChange(),
      });
    } catch {
      // Silently ignore invalid/unavailable Wisp config so demo boot never fails.
    }
  }

  // Browser P2P fabric: persisted hybrid post-quantum identity + Nostr + WebRTC DataChannels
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
  const defaultPeerName = defaultBrowserDisplayName(p2pIdentity.fingerprint);
  const p2pBridge = new BrowserP2PBridge({
    ethSwitch,
    identity: p2pIdentity,
    storage: persistence.scopedStorage(),
    displayName: defaultPeerName,
    zoneName: defaultPeerName.slice(0, 32),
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

  // Automatic Light/Dark mode driven strictly by browser/OS `prefers-color-scheme`.
  const darkMediaQuery = window.matchMedia?.('(prefers-color-scheme: dark)');
  let currentTheme = darkMediaQuery?.matches ? 'dark' : 'light';
  let aftertalkHost = null;
  let webSerial = null;
  let yorefs = null;
  let terminalState = null; // { winEl, host }
  let terminalOpeningPromise = null;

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

  function closeAllTrayPopups() {
    trayMenu?.close();
    desktopIcons?.closeContextMenu();
    networkPopover?.close();
    serialPopover?.close();
  }

  const machineLauncher = createMachineLauncher({
    stageEl,
    wm,
    ethSwitch,
    persistence,
    manifest,
    assetBase,
    getAfterTalkHost: () => aftertalkHost,
    onMachinesChanged: () => {
      desktopIcons?.updateIconStates();
      refreshTaskbar();
    },
  });

  function refreshTaskbar() {
    renderTaskbarWindows({
      taskbarWindowsEl,
      wm,
      currentTheme,
      machines: machineLauncher.machines,
      terminalState,
      aftertalkHost,
      onClosePopups: closeAllTrayPopups,
    });
  }

  trayMenu = createTrayMenuController({
    trayBtn,
    trayMenuEl,
    getAfterTalkHost: () => aftertalkHost,
    onBeforeOpen: () => {
      networkPopover?.close();
      serialPopover?.close();
      desktopIcons?.closeContextMenu();
    },
    onFocusAfterTalk: () => wm.focus('aftertalk'),
  });

  networkPopover = createNetworkPopoverController({
    trayNetworkBtn,
    trayNetworkDot,
    networkPopoverEl,
    ethSwitch,
    vnetRouter,
    p2pBridge,
    persistence,
    manifest,
    getAfterTalkHost: () => aftertalkHost,
    onBeforeOpen: () => {
      trayMenu?.close();
      serialPopover?.close();
      desktopIcons?.closeContextMenu();
    },
  });

  serialPopover = createSerialPopoverController({
    traySerialBtn,
    traySerialDot,
    serialPopoverEl,
    getWebSerial: () => webSerial,
    onBeforeOpen: () => {
      trayMenu?.close();
      networkPopover?.close();
      desktopIcons?.closeContextMenu();
    },
  });

  window.addEventListener('pointerdown', (e) => {
    if (trayMenu.isOpen() && !e.target.closest('#tray-menu, #tray-aftertalk-btn')) {
      trayMenu.close();
    }
    if (desktopIcons?.isContextMenuOpen() && !e.target.closest('#desktop-context-menu')) {
      desktopIcons.closeContextMenu();
    }
    if (networkPopover.isOpen() && !e.target.closest('#network-popover, #tray-network-btn')) {
      networkPopover.close();
    }
    if (serialPopover.isOpen() && !e.target.closest('#serial-popover, #tray-serial-btn')) {
      serialPopover.close();
    }
  });

  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      closeAllTrayPopups();
    }
  });

  window.addEventListener('resize', () => desktopIcons?.closeContextMenu());

  const networkIndicatorInterval = setInterval(() => {
    networkPopover.updateIndicator();
    serialPopover.updateIndicator();
  }, 1000);

  // Automatic event-driven AppleTalk discovery refresh + 15s background poll while visible
  let shuttingDown = false;
  let discoveryRefreshDebounceTimer = null;
  let lastDiscoveryRefreshAt = 0;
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

  // 1. Mount AfterTalk as a full-viewport transparent WebGL2 overlay
  const aftertalkCanvas = document.getElementById('aftertalk-canvas');
  const printBannerEl = document.getElementById('print-banner');
  wm.register('aftertalk', aftertalkCanvas);
  wm.focus('aftertalk');

  wm.onFocusChange = (activeId) => {
    aftertalkHost?.setFocused(activeId === 'aftertalk');
    if (activeId === 'terminal') {
      terminalState?.host?.focus();
    }
    refreshTaskbar();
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
      serialPopover.updateIndicator();
      if (serialPopover.isOpen()) serialPopover.render();
      if (networkPopover.isOpen()) networkPopover.render();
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
    // The address: another person's server can have the same name as this page's own.
    const host = rec.address || rec.server || '';
    const volume = rec.volume || (mountPath ? mountPath.split('/').filter(Boolean).pop() : '') || '';
    const ok = aftertalkHost.openMountedVolume({
      host,
      volume,
      user: creds.isGuest ? '' : creds.username,
      password: creds.isGuest ? '' : creds.password,
      volumePassword: creds.volumePassword || '',
      mountPoint: mountPath,
    });
    wm.focus('aftertalk');
    return ok;
  }

  const sys7Spec = manifest.machines.find((m) => m.id === 'system-7.5.5') || null;
  const sys6Spec = manifest.machines.find((m) => m.id === 'system-6.0.8') || null;
  const initialAfterTalkSize = computeInitialAfterTalkSize(
    stageEl.clientWidth || window.innerWidth || 1440,
    stageEl.clientHeight || Math.max(240, (window.innerHeight || 900) - 36),
    { sys7Spec, sys6Spec },
  );

  aftertalkHost = await startAfterTalkHost({
    canvas: aftertalkCanvas,
    container: stageEl,
    wasmUrl: './AfterTalkGUI.wasm',
    assetRoot: './assets/',
    lanMode: true,
    autoStartP2P: !noP2P,
    transparent: true,
    initialAfterTalkSize,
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
    onSkippedFiles: (skipped) => showSkippedFiles(skipped, false),
    onYoreFSMount: async (reqId, req) => {
      if (!yorefs) {
        aftertalkHost?.completeYoreFSMount(reqId, false, 'The desktop is not ready yet.');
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
          volumePassword: req.volumePassword || '',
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
      try {
        await yorefs.unmount(mountPath);
      } catch (err) {
        console.warn('[AfterTalk YoreFS] Unmount error:', err);
        throw new Error(EJECT_FAILED);
      }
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
      desktopIcons?.syncMountedVolumeIcons(mounts);
    },
  });
  aftertalkHost.syncYoreFSMounts(yorefs.listMounts());

  // 2. Ghostty Terminal Desktop App Window
  function closeTerminalWindow() {
    if (!terminalState) return;
    const st = terminalState;
    terminalState = null;
    try { st.host?.dispose(); } catch {}
    wm.unregister('terminal');
    st.winEl.remove();
    desktopIcons?.updateIconStates();
    refreshTaskbar();
  }

  async function openTerminalWindow() {
    // After `exit` the window only shows old output.
    if (terminalState?.host?.hasExited) closeTerminalWindow();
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
      winEl.dataset.domSurface = 'terminal-window';

      const termRect = computeTerminalWindowRect({
        stageW: stageEl.clientWidth || window.innerWidth || 1440,
        stageH: stageEl.clientHeight || Math.max(240, (window.innerHeight || 900) - 36),
      });
      winEl.style.left = `${termRect.x}px`;
      winEl.style.top = `${termRect.y}px`;
      winEl.style.width = `${termRect.w}px`;
      winEl.style.height = `${termRect.h}px`;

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

      terminalState = { winEl, host: null };
      wm.register('terminal', winEl, {
        onClose: closeTerminalWindow,
        onResize: ({ w, h, maxW, maxH }) => {
          winEl.style.width = `${Math.max(440, Math.min(maxW, w))}px`;
          winEl.style.height = `${Math.max(240, Math.min(maxH, h))}px`;
          terminalState?.host?.fit();
        },
      });
      wm.focus('terminal');
      refreshTaskbar();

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
        desktopIcons?.updateIconStates();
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

  // 3. Classic Mac Desktop Icons (static + dynamic mounted volume icons + context menu)
  desktopIcons = createDesktopIconsController({
    stageEl,
    iconsEl,
    contextMenuEl: desktopContextMenuEl,
    manifest,
    getCurrentTheme: () => currentTheme,
    closeAllPopups: closeAllTrayPopups,
    hasMachine: (id) => machineLauncher.hasMachine(id),
    onOpenAfterTalk: () => {
      aftertalkHost?.openChooser();
      wm.focus('aftertalk');
    },
    onSelectTerminal: () => {
      if (terminalState) wm.focus('terminal');
    },
    onOpenTerminal: () => { void openTerminalWindow(); },
    onSelectMachine: (id) => {
      if (machineLauncher.hasMachine(id)) wm.focus(`machine-${id}`);
    },
    onOpenMachine: (id) => { void machineLauncher.launchMachine(id); },
    onOpenMountedVolume: (mountRecord) => openMountedVolumeInFinder(mountRecord),
    onOpenMountInTerminal: async (mountRecord) => {
      const term = await openTerminalWindow();
      await term?.openAtPath(mountRecord.path);
    },
    onEjectMount: async (mountRecord) => {
      try {
        await yorefs?.unmount(mountRecord.path);
      } catch {
        showMessage(`“${mountRecord.volume}” could not be ejected`, EJECT_FAILED);
      }
    },
  });
  desktopIcons.syncMountedVolumeIcons(yorefs.listMounts());

  refreshTaskbar();
  networkPopover.updateIndicator();
  serialPopover.updateIndicator();

  // Persistence handoff & lifecycle shutdown
  async function saveForHandoff() {
    if (!await persistence.flush()) throw new Error('The browser could not store the changes.');
  }

  /** Saves and ends this session. When saving fails at first, the session goes on. Later it can't. */
  async function stopSessionForHandoff() {
    if (!shuttingDown) {
      await terminalState?.host?.shell.flushFiles();
      await machineLauncher.persistAllPram();
      await saveForHandoff();
      await endSession();
    }
    // Ending it may have changed something.
    try {
      await saveForHandoff();
    } catch (err) {
      throw Object.assign(err, { hasEndedSession: true });
    }
    await persistence.close();
  }

  async function endSession() {
    shuttingDown = true;
    clearInterval(networkIndicatorInterval);
    clearInterval(discoveryPollInterval);
    clearTimeout(discoveryRefreshDebounceTimer);
    discoveryRefreshDebounceTimer = null;
    closeAllTrayPopups();

    await machineLauncher.persistAllPram();
    await machineLauncher.stopAllMachines();

    await terminalState?.host?.shell.saveFiles();
    closeTerminalWindow();
    try { await yorefs?.unmountAll(); } catch {}
    try { aftertalkHost?.shutdownForHandoff(); } catch {}
    try { p2pBridge.stop(); } catch {}
    try { vnetRouter.disableWisp(); } catch {}
    try { await webSerial?.closeAll(); } catch {}
  }

  async function resetDemoPersistence({ reload = false } = {}) {
    shuttingDown = true;
    clearInterval(networkIndicatorInterval);
    clearInterval(discoveryPollInterval);
    clearTimeout(discoveryRefreshDebounceTimer);
    discoveryRefreshDebounceTimer = null;
    closeAllTrayPopups();

    await machineLauncher.stopAllMachines();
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
    await machineLauncher.persistAllPram();
    await persistence.flush();
  });
  profileOwnership(stopSessionForHandoff);

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden' && !shuttingDown) {
      void machineLauncher.persistAllPram().then(() => persistence.flush());
    }
  });
  window.addEventListener('pagehide', () => {
    if (!shuttingDown) {
      void machineLauncher.persistAllPram().then(() => persistence.flush());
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
    // Over an emulator, the Terminal or the taskbar there is no AfterTalk window to find.
    const point = e.target?.closest?.('[data-dom-surface], .mac-window') ? null : { x: e.clientX, y: e.clientY };
    wm.focus('aftertalk');
    const skipped = await readFiles([...files], (name, bytes) => aftertalkHost.dropFile(name, bytes, point));
    if (skipped.length > 0) showSkippedFiles(skipped, true);
  });

  // Hide boot splash once AfterTalk is live
  bootOverlay?.classList.add('hidden');

  // Auto-boot Classic Macs (System 6.0.8 + System 7.5.5 on desktop viewports, or
  // explicit URL overrides via ?autoboot= / ?boot= / ?machine= / ?noautoboot=1)
  // once AfterTalk's EtherTalk LAN node is ready.
  const autoStartMachineIds = resolveAutoBootMachineIds(manifest, {
    search: location.search,
    stageW: stageEl.clientWidth || window.innerWidth || 1440,
    stageH: stageEl.clientHeight || Math.max(240, (window.innerHeight || 900) - 36),
  });
  if (autoStartMachineIds.length > 0) {
    (async () => {
      const deadline = performance.now() + 8000;
      while (performance.now() < deadline) {
        const st = aftertalkHost?.getStatus();
        if (st?.nodeAddress && st?.serverRunning) break;
        await new Promise((r) => setTimeout(r, 150));
      }
      for (const machineId of autoStartMachineIds) {
        if (!machineLauncher.hasMachine(machineId)) {
          void machineLauncher.launchMachine(machineId);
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
    launchMachine: (machineId) => machineLauncher.launchMachine(machineId),
    stopMachine: (machineId) => machineLauncher.stopMachine(machineId),
    focusWindow(id) {
      wm.focus(id);
    },
    getTheme() {
      return currentTheme;
    },
    openTrayMenu: () => trayMenu.open(),
    closeTrayMenu: () => trayMenu.close(),
    openNetworkPopover: () => networkPopover.open(),
    closeNetworkPopover: () => networkPopover.close(),
    openSerialPopover: () => serialPopover.open(),
    closeSerialPopover: () => serialPopover.close(),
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
    // Only for the demo's own tests, which serve it from this computer. The published demo doesn't have it:
    // AI agents go through WebMCP, with its on/off switch and read-only mode.
    callTool: location.hostname === '127.0.0.1'
      ? (name, args, opts) => aftertalkHost.callMCPTool(name, args, { clientName: 'Demo page', ...opts })
      : undefined,
    getWebMCP() {
      return aftertalkHost?.webmcp || null;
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
          networkPopover.onWispStateChange();
        };
        const status = vnetRouter.enableWisp(normalized);
        networkPopover.onWispStateChange();
        return status;
      },
      disable: () => {
        vnetRouter.disableWisp();
        networkPopover.onWispStateChange();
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
      await machineLauncher.persistAllPram();
      await persistence.flush();
      return { ...persistence.stats };
    },
    async resetPersistence(opts = {}) {
      await resetDemoPersistence(opts);
    },
    setAppearanceMode(mode) {
      aftertalkHost?.setAppearanceMode(mode);
    },
    openLaserWriterUtility() {
      aftertalkHost?.openLaserWriterUtility();
      wm.focus('aftertalk');
    },
    getMachine: (machineId) => machineLauncher.getMachineApi(machineId),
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
