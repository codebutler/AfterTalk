// desktop.mjs
// Browser desktop shell coordinating:
// 1. Real `AfterTalkGUI.wasm` (WebGL2 Dear ImGui + Mac OS 9 Platinum)
// 2. Live Classic Mac OS emulators (Basilisk II WASM Workers)
// 3. Shared pure-JS IEEE 802.1D L2 learning Ethernet switch carrying live
//    EtherTalk Phase 2 (AARP, DDP, NBP, ATP, ASP, AFP) frames between all nodes.

import { L2EthernetSwitch } from './l2-switch.mjs';
import { startAfterTalkHost } from './aftertalk-host.mjs';
import { startBasiliskMachine } from './basilisk-host.mjs';

const MAX_RECENT_FRAMES = 200;

function resolveAssetBase(manifest) {
  const params = new URLSearchParams(location.search);
  const override = params.get('assetBase') || window.AFTERTALK_DEMO_ASSET_BASE || manifest.defaultAssetBaseUrl || './machines/';
  return override.endsWith('/') ? override : `${override}/`;
}

async function fetchBinaryWithProgress(url, label, onProgress) {
  const res = await fetch(url);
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
    const resizeHandle = el.querySelector('.mac-resize-handle');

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

    if (resizeHandle) {
      let resizing = false;
      let startX = 0;
      let startY = 0;
      let origW = 0;
      let origH = 0;

      resizeHandle.addEventListener('pointerdown', (e) => {
        if (e.button !== 0) return;
        this.focus(id);
        resizing = true;
        startX = e.clientX;
        startY = e.clientY;
        origW = el.offsetWidth;
        origH = el.offsetHeight;
        resizeHandle.setPointerCapture?.(e.pointerId);
        e.preventDefault();
        e.stopPropagation();
      });

      resizeHandle.addEventListener('pointermove', (e) => {
        if (!resizing) return;
        const w = Math.max(460, origW + (e.clientX - startX));
        const h = Math.max(360, origH + (e.clientY - startY));
        el.style.width = `${w}px`;
        el.style.height = `${h}px`;
      });

      const endResize = () => { resizing = false; };
      resizeHandle.addEventListener('pointerup', endResize);
      resizeHandle.addEventListener('pointercancel', endResize);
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

async function bootDesktop() {
  const stageEl = document.getElementById('desktop-stage');
  const iconsEl = document.getElementById('desktop-icons');
  const lanStatusEl = document.getElementById('lan-status');
  const themeBtn = document.getElementById('theme-toggle-btn');
  const refreshLanBtn = document.getElementById('refresh-lan-btn');
  const bootOverlay = document.getElementById('boot-overlay');
  const bootStatus = document.getElementById('boot-status');
  const setBootStatus = (msg) => { if (bootStatus) bootStatus.textContent = msg; };

  const wm = new DesktopWindowManager(stageEl);

  // Recent frame ring buffer for live EtherTalk telemetry and automated verification.
  const recentFrames = [];
  const ethSwitch = new L2EthernetSwitch({
    onFrame(info) {
      recentFrames.push({ t: Math.round(performance.now()), ...info });
      if (recentFrames.length > MAX_RECENT_FRAMES) recentFrames.shift();
    },
  });

  // Load machine catalog manifest
  const manifestRes = await fetch('./machines.json');
  if (!manifestRes.ok) throw new Error(`Failed to load machines.json (HTTP ${manifestRes.status})`);
  const manifest = await manifestRes.json();
  const assetBase = resolveAssetBase(manifest);

  // Running Classic Mac instances: machineId -> { spec, winEl, canvas, host, detachSwitch, state }
  const machines = new Map();

  // Theme management synced across desktop shell + AfterTalkGUI.wasm
  let currentTheme = window.matchMedia?.('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  let aftertalkHost = null;

  function applyTheme(mode) {
    currentTheme = mode === 'dark' ? 'dark' : 'light';
    document.documentElement.dataset.theme = currentTheme;
    if (themeBtn) {
      themeBtn.textContent = currentTheme === 'dark' ? 'Light Platinum' : 'Dark Platinum';
    }
    aftertalkHost?.setAppearanceMode(currentTheme);
  }
  applyTheme(currentTheme);

  themeBtn?.addEventListener('click', () => {
    applyTheme(currentTheme === 'dark' ? 'light' : 'dark');
  });

  // 1. Mount AfterTalk Window (open by default on the left side of the desktop!)
  const aftertalkWin = document.getElementById('window-aftertalk');
  const aftertalkBody = document.getElementById('aftertalk-body');
  const aftertalkCanvas = document.getElementById('aftertalk-canvas');

  // Position cleanly for zero-overlap side-by-side layout on 1440x900:
  // AfterTalk (16..688, width 672 -> fits full Chooser cleanly), gap 12px,
  // System 7.5.5 (700..1344, width 644), right gutter (1344..1440) for desktop icons.
  const stageW = Math.max(1024, stageEl.clientWidth || window.innerWidth);
  const stageH = Math.max(640, stageEl.clientHeight || (window.innerHeight - 28));
  const atWidth = stageW >= 1400 ? 672 : Math.min(672, Math.max(520, Math.round(stageW * 0.46)));
  const atHeight = Math.min(620, Math.max(480, stageH - 72));
  aftertalkWin.style.left = '16px';
  aftertalkWin.style.top = '18px';
  aftertalkWin.style.width = `${atWidth}px`;
  aftertalkWin.style.height = `${atHeight}px`;

  wm.register('aftertalk', aftertalkWin);
  wm.focus('aftertalk');

  wm.onFocusChange = (activeId) => {
    aftertalkHost?.setFocused(activeId === 'aftertalk');
  };

  aftertalkHost = await startAfterTalkHost({
    canvas: aftertalkCanvas,
    container: aftertalkBody,
    wasmUrl: './AfterTalkGUI.wasm',
    assetRoot: './assets/',
    lanMode: true,
    onEthTx: (frame) => ethSwitch.send('aftertalk', frame),
    onStatus: setBootStatus,
    isFocused: () => wm.activeId === 'aftertalk',
    onFocusRequest: () => wm.focus('aftertalk'),
  });
  aftertalkHost.setAppearanceMode(currentTheme);
  ethSwitch.attach('aftertalk', (frame) => aftertalkHost.receiveEthernet(frame));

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

  refreshLanBtn?.addEventListener('click', () => {
    aftertalkHost?.triggerNBPRefresh();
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
    const rightGutter = 96;
    const idealLeft = 16 + atWidth + 12 + offsetIdx * 28;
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
      machines.delete(machineId);
      record.detachSwitch?.();
      try { await record.host?.destroy(); } catch {}
      wm.unregister(winId);
      winEl.remove();
      updateIconStates();
    };

    wm.register(winId, winEl, { onClose: stopThisMachine });
    wm.focus(winId);
    updateIconStates();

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

      const [romBytes, diskBytes] = await Promise.all([
        fetchBinaryWithProgress(romUrl, 'Quadra 650 ROM', progressCb),
        fetchBinaryWithProgress(diskUrl, `${spec.name} HD`, progressCb),
      ]);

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

      if (!machines.has(machineId)) return null; // closed while loading

      if (bootSub) bootSub.textContent = 'Booting Classic Mac OS over EtherTalk Phase 2…';
      record.state = 'booting';

      const portId = machineId;
      const host = await startBasiliskMachine({
        engineUrl,
        canvas,
        romBytes,
        diskBytes,
        extraDisks,
        ramsize: spec.ramBytes || 16 * 1024 * 1024,
        screenW: macW,
        screenH: macH,
        appletalk: spec.appletalk !== false,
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

  // 3. Classic Mac Desktop Icons (right side of Platinum desktop)
  const iconButtons = new Map();

  function addDesktopIcon({ id, label, subtitle, iconUrl, onOpen }) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'desktop-icon';
    btn.dataset.iconId = id;
    btn.title = subtitle || label;
    btn.innerHTML = `
      <span class="desktop-icon-art"><img src="${iconUrl}" alt="" width="32" height="32" /></span>
      <span class="desktop-icon-label">${label}</span>
    `;
    btn.addEventListener('click', (e) => {
      e.stopPropagation();
      for (const el of iconsEl.querySelectorAll('.desktop-icon')) {
        el.classList.toggle('selected', el === btn);
      }
    });
    btn.addEventListener('dblclick', (e) => {
      e.stopPropagation();
      onOpen();
    });
    btn.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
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
    subtitle: 'Focus AfterTalk (Mac OS 9 Platinum)',
    iconUrl: './assets/Icons/aftertalk_128.png',
    onOpen: () => wm.focus('aftertalk'),
  });

  for (const spec of manifest.machines) {
    addDesktopIcon({
      id: spec.id,
      label: spec.name,
      subtitle: `Double-click to boot ${spec.name} (${spec.subtitle}) on virtual AppleTalk LAN`,
      iconUrl: spec.icon,
      onOpen: () => void launchMachine(spec.id),
    });
  }

  // 4. Live Virtual AppleTalk LAN status readout in the desktop bar
  setInterval(() => {
    if (!lanStatusEl) return;
    const sw = ethSwitch.snapshot();
    const st = aftertalkHost?.getStatus();
    const addr = st?.nodeAddress ? `Node ${st.nodeAddress}` : 'Probing AARP…';
    const peers = sw.ports.length;
    lanStatusEl.textContent =
      `EtherTalk LAN: ${addr} • ${peers} ${peers === 1 ? 'port' : 'ports'} • ` +
      `${sw.stats.totalFrames} frames (AARP ${sw.stats.aarpFrames}, NBP ${sw.stats.nbpFrames}, ATP ${sw.stats.atpFrames})`;
  }, 500);

  // Hide boot splash once AfterTalk is live
  bootOverlay?.classList.add('hidden');

  // 5. Public automation & developer API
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
    },
    focusWindow(id) {
      wm.focus(id);
    },
    setTheme(mode) {
      applyTheme(mode);
    },
    getTheme() {
      return currentTheme;
    },
    getAfterTalkStats() {
      return aftertalkHost?.getStats() || null;
    },
    getAfterTalkStatus() {
      return aftertalkHost?.getStatus() || null;
    },
    triggerNBPRefresh() {
      aftertalkHost?.triggerNBPRefresh();
    },
    getSwitchSnapshot() {
      return {
        ...ethSwitch.snapshot(),
        recentFrames: recentFrames.slice(-60),
      };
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
      };
    },
  };
}

bootDesktop().catch((err) => {
  console.error('[AfterTalk Virtual LAN Demo Error]', err);
  const title = document.getElementById('boot-title');
  const status = document.getElementById('boot-status');
  if (title) title.textContent = 'AfterTalk Demo Failed to Start';
  if (status) status.textContent = String(err?.message || err);
});
