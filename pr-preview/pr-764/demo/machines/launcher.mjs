// machines/launcher.mjs
// Classic Mac OS emulator window launcher & lifecycle manager for Basilisk II,
// SheepShaver, and Snow WASM workers bridged onto the shared L2 Ethernet switch.

import { startBasiliskMachine } from '../basilisk-host.mjs';
import { startSnowMachine } from '../snow-host.mjs';
import {
  DESKTOP_LAYOUT_CONSTANTS,
  computeMachineWindowPlacement,
  computeResizedMachineBox,
  selectMainAfterTalkRect,
} from '../ui/desktop-layout.mjs';
import { isLoopbackHost } from '../link-options.mjs';
import { fetchDiskChanges, applyDiskChanges } from './disk-changes.mjs';

/**
 * Finds where the emulator engines, ROMs and disk images come from.
 *
 * `?assets=` (or `?assetBase=`) in the page address picks another place, for tests. The engines are
 * JavaScript that runs in this site's origin, and anyone can make a link, so the address may only
 * name this site, the asset host of the manifest or the page's own configuration, or, while the page
 * itself is served from this computer, another local server.
 *
 * @param {object} manifest - Parsed `machines.json`
 * @param {{ location?: Location, configured?: string }} [page]
 */
export function resolveAssetBase(
  manifest,
  { location = globalThis.location, configured = globalThis.window?.AFTERTALK_DEMO_ASSET_BASE } = {},
) {
  const known = [configured, manifest.assetBaseUrl, manifest.defaultAssetBaseUrl].filter(Boolean);
  let base = known[0] || './assets/';

  const params = new URLSearchParams(location.search);
  const requested = params.get('assets') || params.get('assetBase');
  if (requested) {
    const here = new URL(location.href);
    const url = URL.canParse(requested, here) ? new URL(requested, here) : null;
    const isWeb = url?.protocol === 'https:' || url?.protocol === 'http:';
    const trusted = isWeb && (
      url.origin === here.origin
      || known.some((entry) => new URL(entry, here).origin === url.origin)
      || (isLoopbackHost(here.hostname) && isLoopbackHost(url.hostname))
    );
    if (trusted) {
      base = requested;
    } else {
      console.warn('[demo] Ignored the asset address in the link: it is not on a known host.');
    }
  }
  return base.endsWith('/') ? base : `${base}/`;
}

export async function fetchBinaryWithProgress(url, label, onProgress) {
  const res = await fetch(url, { mode: 'cors', credentials: 'omit' });
  if (!res.ok) throw new Error(`Failed to fetch ${label} (${url}): HTTP ${res.status}`);
  const total = Number(res.headers.get('Content-Length') || 0);
  if (!res.body || !total) {
    const buf = new Uint8Array(await res.arrayBuffer());
    onProgress?.(label, buf.byteLength, buf.byteLength);
    return buf;
  }
  const reader = res.body.getReader();
  // Write directly into a single pre-allocated buffer when Content-Length is known,
  // avoiding a 2x transient memory spike when multiple Classic Mac disk images finish
  // downloading simultaneously. Fall back to chunk concatenation only if the stream
  // exceeds the declared Content-Length.
  let out = new Uint8Array(total);
  let overflowChunks = null;
  let loaded = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    if (!overflowChunks && loaded + value.byteLength <= out.byteLength) {
      out.set(value, loaded);
    } else {
      if (!overflowChunks) {
        overflowChunks = [out.subarray(0, loaded)];
      }
      overflowChunks.push(value);
    }
    loaded += value.byteLength;
    onProgress?.(label, loaded, total);
  }
  if (!overflowChunks) {
    return loaded === out.byteLength ? out : out.subarray(0, loaded);
  }
  const merged = new Uint8Array(loaded);
  let off = 0;
  for (const c of overflowChunks) {
    merged.set(c, off);
    off += c.byteLength;
  }
  return merged;
}

export function createMachineLauncher({
  stageEl,
  wm,
  ethSwitch,
  persistence,
  manifest,
  assetBase,
  getAfterTalkHost,
  onMachinesChanged,
}) {
  // Running Classic Mac instances: machineId -> { spec, winEl, canvas, host, detachSwitch, state, error }
  const machines = new Map();

  async function persistAllPram() {
    for (const [machineId, rec] of machines.entries()) {
      try {
        const pram = rec.host?.getPramBytes?.();
        if (pram && pram.byteLength > 0) {
          await persistence.setMeta(`pram:${machineId}`, new Uint8Array(pram));
        }
      } catch {}
    }
  }

  async function stopMachine(machineId, { savePram = false } = {}) {
    const rec = machines.get(machineId);
    if (!rec) return;
    if (savePram) {
      try {
        const pram = rec.host?.getPramBytes?.();
        if (pram && pram.byteLength > 0) {
          await persistence.setMeta(`pram:${machineId}`, new Uint8Array(pram));
        }
      } catch {}
    }
    machines.delete(machineId);
    rec.detachSwitch?.();
    // Before the emulator stops, since the user can open this machine again meanwhile.
    wm.unregister(`machine-${machineId}`);
    rec.winEl.remove();
    try { await rec.host?.destroy(); } catch {}
    onMachinesChanged?.();
  }

  async function stopAllMachines() {
    for (const [machineId, rec] of Array.from(machines.entries())) {
      machines.delete(machineId);
      rec.detachSwitch?.();
      // Before the emulator stops, since the user can open this machine again meanwhile.
      wm.unregister(`machine-${machineId}`);
      rec.winEl.remove();
      try { await rec.host?.destroy(); } catch {}
    }
    onMachinesChanged?.();
  }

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
    winEl.dataset.domSurface = 'machine-window';

    const macW = spec.screenWidth || 640;
    const macH = spec.screenHeight || 480;
    const afterTalkRect = selectMainAfterTalkRect(getAfterTalkHost()?.getWindowRects?.());
    const placement = computeMachineWindowPlacement({
      machineId,
      spec,
      stageW: stageEl.clientWidth || window.innerWidth || 1440,
      stageH: stageEl.clientHeight || Math.max(240, (window.innerHeight || 900) - 36),
      afterTalkRect,
      manifest,
      openMachineIds: Array.from(machines.keys()),
    });
    winEl.style.left = `${placement.x}px`;
    winEl.style.top = `${placement.y}px`;

    winEl.innerHTML = `
      <div class="mac-titlebar">
        <button class="mac-close-box" title="Power Off ${spec.name}" aria-label="Power Off"></button>
        <div class="mac-title-stripes"></div>
        <span class="mac-title-text">${spec.name}</span>
        <div class="mac-title-stripes"></div>
        <button class="mac-zoom-box" title="Actual Size" aria-label="Actual Size"></button>
        <button class="mac-collapse-box" title="Collapse" aria-label="Collapse"></button>
      </div>
      <div class="mac-window-body machine-body">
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
        <span class="mac-led" title="EtherTalk LAN Activity"></span>
        <span class="machine-net-label">EtherTalk: initializing…</span>
      </div>
      <div class="mac-resize-handle" title="Resize ${spec.name}"></div>
    `;

    stageEl.appendChild(winEl);
    const canvas = winEl.querySelector('.machine-canvas');
    const bodyEl = winEl.querySelector('.machine-body');
    let scale = 1;
    let zoomedFromScale = null; // scale to return to when zooming back from actual size
    const applyBox = (box) => {
      scale = box.scale;
      winEl.style.width = `${box.outerW}px`;
      bodyEl.style.width = `${box.bodyW}px`;
      bodyEl.style.height = `${box.bodyH}px`;
      // Whole multiples stay pixel-sharp; fractional scales are smoothed.
      canvas.classList.toggle('is-scaled', !Number.isInteger(box.scale));
    };
    applyBox(placement);
    const boxAtScale = (s) => {
      const bodyW = Math.round(canvas.width * s);
      const bodyH = Math.round(canvas.height * s);
      return {
        bodyW,
        bodyH,
        outerW: bodyW + DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_W,
        scale: s,
      };
    };
    // Classic zoom box: toggles between actual size (1 guest pixel = 1 CSS pixel)
    // and the last size the user chose.
    const toggleZoom = () => {
      if (scale !== 1) {
        zoomedFromScale = scale;
        applyBox(boxAtScale(1));
      } else if (zoomedFromScale) {
        applyBox(boxAtScale(zoomedFromScale));
      }
      // Pull the window back so a larger size stays on the stage where it can fit.
      const keepInside = (pos, size, stage) => Math.max(0, Math.min(pos, stage - size - 8));
      winEl.style.left = `${keepInside(winEl.offsetLeft, winEl.offsetWidth, stageEl.clientWidth)}px`;
      winEl.style.top = `${keepInside(winEl.offsetTop, winEl.offsetHeight, stageEl.clientHeight)}px`;
    };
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

    wm.register(winId, winEl, {
      onClose: () => { void stopMachine(machineId, { savePram: true }); },
      onZoom: toggleZoom,
      // The canvas backing store tracks the guest's current video mode.
      onResize: ({ w, h, maxW, maxH }) => applyBox(computeResizedMachineBox({
        nativeW: canvas.width,
        nativeH: canvas.height,
        outerW: w,
        outerH: h,
        maxOuterW: maxW,
        maxOuterH: maxH,
      })),
    });
    wm.focus(winId);
    onMachinesChanged?.();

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

      const [romBytes, diskBytes, diskChanges] = await Promise.all([
        fetchBinaryWithProgress(romUrl, romLabel, progressCb),
        fetchBinaryWithProgress(diskUrl, `${spec.name} HD`, progressCb),
        fetchDiskChanges(spec.assets.diskChanges),
      ]);
      record.hasDiskChanges = await applyDiskChanges(diskBytes, diskChanges);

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

      // Closed while loading, and perhaps opened again since: then a newer record starts this machine.
      if (machines.get(machineId) !== record) return null;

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
          getAfterTalkHost()?.triggerNBPRefresh();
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

      if (machines.get(machineId) !== record) { // closed while the emulator started
        await host.destroy();
        return null;
      }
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

  function getMachineApi(machineId) {
    const rec = machines.get(machineId);
    if (!rec) return null;
    return {
      state: rec.state,
      error: rec.error,
      hasDiskChanges: Boolean(rec.hasDiskChanges),
      stats: rec.host?.getStats() || null,
      sendMouseMove: (x, y) => rec.host?.sendMouseMove(x, y),
      sendMouseButton: (down, x, y) => rec.host?.sendMouseButton(down, x, y),
      sendKey: (code, down) => rec.host?.sendKey(code, down),
      getDiskBytes: () => rec.host?.getDiskBytes?.() || null,
      getPramBytes: () => rec.host?.getPramBytes?.() || null,
    };
  }

  return {
    machines,
    launchMachine,
    stopMachine,
    stopAllMachines,
    persistAllPram,
    hasMachine: (id) => machines.has(id),
    getMachineApi,
  };
}
