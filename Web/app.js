// app.js
// Main controller for the AfterTalk Classic Mac OS 8/9 Platinum Browser UI.
// Connects `AfterTalkEmbed.wasm` over RFC 6455 binary WebSocket (`/ws`) OR runs
// an instant Local Two-Station Demo (using two WASM instances when available, or
// the built-in Classic Mac demo volume fallback when WASM is not compiled yet).

import {
  OP,
  RecordWriter,
  WasmStation,
  WasmAFPClient,
  loadEmbedWasmModule,
  randomStationMAC,
  formatMAC,
} from "./embed-station.js";
import {
  parseResourceFork,
  parseMacBinary,
  fourCC,
  decodeMacRoman,
  decodeSTR,
  decodeSTRList,
  decodeVers,
  decodeICNSharp,
  decodeICL8,
  decodeMacSound,
  decodePICTHeader,
  formatHexDump,
} from "./resource-fork.js";
import { createDemoVolumes, DemoVolumeHost, LocalDemoClient } from "./demo-volume.js";

// MARK: - Authentic Classic Mac 16x16 & 32x32 Inline SVG Icons

const CLASSIC_ICONS = {
  appleshare32: `<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
    <rect x="4" y="4" width="24" height="17" fill="#eeeeee" stroke="#000" stroke-width="1.2"/>
    <rect x="7" y="7" width="18" height="10" fill="#6666cc" stroke="#000" stroke-width="1"/>
    <rect x="11" y="21" width="10" height="3" fill="#bbbbbb" stroke="#000" stroke-width="1"/>
    <rect x="3" y="25" width="26" height="4" fill="#cccccc" stroke="#000" stroke-width="1.2"/>
    <line x1="16" y1="24" x2="16" y2="29" stroke="#000" stroke-width="1.2"/>
    <rect x="13" y="26" width="6" height="2" fill="#6666cc"/>
  </svg>`,
  volume32: `<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
    <rect x="3" y="9" width="26" height="15" fill="#dddddd" stroke="#000" stroke-width="1.2"/>
    <line x1="4" y1="10" x2="28" y2="10" stroke="#fff" stroke-width="1"/>
    <rect x="6" y="13" width="20" height="2" fill="#888888"/>
    <rect x="22" y="19" width="4" height="2" fill="#339933"/>
    <rect x="6" y="19" width="8" height="2" fill="#555555"/>
  </svg>`,
  resedit32: `<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
    <rect x="5" y="4" width="22" height="24" fill="#ffffff" stroke="#000" stroke-width="1.2"/>
    <rect x="7" y="6" width="18" height="6" fill="#ccccff" stroke="#000" stroke-width="1"/>
    <rect x="8" y="15" width="7" height="10" fill="#dddddd" stroke="#000" stroke-width="1"/>
    <rect x="17" y="15" width="7" height="10" fill="#dddddd" stroke="#000" stroke-width="1"/>
    <line x1="10" y1="9" x2="22" y2="9" stroke="#000" stroke-width="1.2"/>
  </svg>`,
  note32: `<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
    <path d="M5 4h22v18H14l-6 6v-6H5z" fill="#ffffff" stroke="#000" stroke-width="1.4"/>
    <circle cx="16" cy="10" r="1.5" fill="#000"/>
    <rect x="14.7" y="13" width="2.6" height="6" fill="#000"/>
  </svg>`,
  caution32: `<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
    <polygon points="16,3 30,28 2,28" fill="#ffcc00" stroke="#000" stroke-width="1.5"/>
    <rect x="14.7" y="11" width="2.6" height="9" fill="#000"/>
    <rect x="14.7" y="22.5" width="2.6" height="2.6" fill="#000"/>
  </svg>`,
  stop32: `<svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
    <polygon points="10,2 22,2 30,10 30,22 22,30 10,30 2,22 2,10" fill="#cc3333" stroke="#000" stroke-width="1.5"/>
    <rect x="7" y="14" width="18" height="4" fill="#ffffff"/>
  </svg>`,
  folder16: `<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
    <path d="M1 4h5l1.5 2H15v8H1z" fill="#ccccff" stroke="#000" stroke-width="1"/>
    <line x1="2" y1="7" x2="14" y2="7" stroke="#ffffff" stroke-width="1"/>
  </svg>`,
  app16: `<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
    <polygon points="8,1 15,8 8,15 1,8" fill="#eeeeee" stroke="#000" stroke-width="1"/>
    <rect x="6" y="6" width="4" height="4" fill="#6666cc" stroke="#000" stroke-width="0.8"/>
  </svg>`,
  doc16: `<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
    <path d="M3 1h7l3 3v11H3z" fill="#ffffff" stroke="#000" stroke-width="1"/>
    <polyline points="10,1 10,4 13,4" fill="none" stroke="#000" stroke-width="1"/>
    <line x1="5" y1="7" x2="11" y2="7" stroke="#666" stroke-width="1"/>
    <line x1="5" y1="10" x2="11" y2="10" stroke="#666" stroke-width="1"/>
  </svg>`,
  sound16: `<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
    <polygon points="2,6 6,6 10,2 10,14 6,10 2,10" fill="#dddddd" stroke="#000" stroke-width="1"/>
    <path d="M12 5c1.5 1.5 1.5 4.5 0 6" fill="none" stroke="#000" stroke-width="1.2"/>
  </svg>`,
  pict16: `<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
    <rect x="2" y="2" width="12" height="12" fill="#ffffff" stroke="#000" stroke-width="1"/>
    <circle cx="6" cy="6" r="1.5" fill="#6666cc"/>
    <polygon points="3,13 8,7 13,13" fill="#9999cc" stroke="#000" stroke-width="0.8"/>
  </svg>`,
};

function populateStaticIcons() {
  document.querySelectorAll("[data-icon]").forEach((el) => {
    const key = el.dataset.icon;
    if (CLASSIC_ICONS[key]) el.innerHTML = CLASSIC_ICONS[key];
  });
}

// MARK: - Application State

const state = {
  wasmModule: null,
  bridgeStatus: null,
  linkMode: "demo", // "ws" | "demo"
  ws: null,
  wsConnected: false,
  clientStation: null,
  demoServerStation: null,
  afpClient: null,
  localMAC: randomStationMAC(),

  servers: [],
  selectedServerIndex: -1,

  session: null,      // { handle, server, info }
  volume: null,       // { volumeID, name, bytesFree, bytesTotal, attributes }
  pathStack: [],      // [{ dirID, name }]
  entries: [],
  selectedNodeID: null,
  sortKey: "name",
  sortAsc: true,

  // Resource inspector state
  inspectorFile: null,
  inspectorResources: [],
  inspectorSelectedType: null,
  inspectorSelectedIndex: -1,

  zCounter: 100,
};

// MARK: - DOM Helpers

const $ = (id) => document.getElementById(id);

function defaultWebSocketURL() {
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  return `${proto}//${location.host}/ws`;
}

function formatBytes(n) {
  if (n === 0) return "0 bytes";
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} K`;
  return `${(n / (1024 * 1024)).toFixed(1)} MB`;
}

const AFP_EPOCH_MS = Date.UTC(2000, 0, 1, 0, 0, 0);
function formatAFPDate(afpSeconds) {
  if (afpSeconds === -2147483648 || afpSeconds === 0) return "—";
  const d = new Date(AFP_EPOCH_MS + afpSeconds * 1000);
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
}

function itemTypeCreator(entry) {
  if (entry.isDirectory) return "Folder";
  const t = fourCC(entry.finderInfo, 0);
  const c = fourCC(entry.finderInfo, 4);
  if (t === "\0\0\0\0" && c === "\0\0\0\0") return "—";
  return `${t}/${c}`;
}

function itemKind(entry) {
  if (entry.isDirectory) return "Folder";
  const t = fourCC(entry.finderInfo, 0);
  if (t === "APPL") return "Application";
  if (t === "FNDR") return "System file";
  if (t === "TEXT") return "SimpleText doc";
  if (t === "sfil") return "Sound file";
  if (t === "PICT") return "PICT image";
  return "Document";
}

function itemIconHTML(entry) {
  if (entry.isDirectory) return CLASSIC_ICONS.folder16;
  const t = fourCC(entry.finderInfo, 0);
  if (t === "APPL" || t === "FNDR") return CLASSIC_ICONS.app16;
  if (t === "sfil") return CLASSIC_ICONS.sound16;
  if (t === "PICT") return CLASSIC_ICONS.pict16;
  return CLASSIC_ICONS.doc16;
}

// MARK: - Window Manager (Focus, Dragging, Zoom, WindowShade, Menu Bar)

function focusWindow(winEl) {
  if (!winEl) return;
  document.querySelectorAll(".mac-window:not(.mac-dialog)").forEach((w) => w.classList.remove("active"));
  winEl.hidden = false;
  winEl.classList.add("active");
  winEl.style.zIndex = String(++state.zCounter);
}

function initWindowManager() {
  document.querySelectorAll(".mac-window:not(.mac-dialog)").forEach((win) => {
    win.addEventListener("mousedown", () => focusWindow(win));
  });

  document.querySelectorAll("[data-close]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const target = $(btn.dataset.close);
      if (target) target.hidden = true;
    });
  });

  document.querySelectorAll("[data-shade]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const target = $(btn.dataset.shade);
      if (target) target.classList.toggle("shaded");
    });
  });

  document.querySelectorAll("[data-zoom]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const target = $(btn.dataset.zoom);
      if (target) target.classList.toggle("zoomed");
    });
  });

  // Classic window dragging by title bar
  let drag = null;
  document.querySelectorAll("[data-drag-handle]").forEach((bar) => {
    bar.addEventListener("mousedown", (e) => {
      if (e.target.closest("button")) return;
      const win = $(bar.dataset.dragHandle);
      if (!win || win.classList.contains("zoomed")) return;
      focusWindow(win);
      drag = {
        win,
        startX: e.clientX,
        startY: e.clientY,
        origLeft: win.offsetLeft,
        origTop: win.offsetTop,
      };
    });
  });

  window.addEventListener("mousemove", (e) => {
    if (!drag) return;
    const nx = Math.max(0, drag.origLeft + (e.clientX - drag.startX));
    const ny = Math.max(0, drag.origTop + (e.clientY - drag.startY));
    drag.win.style.left = `${nx}px`;
    drag.win.style.top = `${ny}px`;
  });

  window.addEventListener("mouseup", () => {
    drag = null;
  });

  // Menu bar dropdowns
  document.querySelectorAll(".menu-root").forEach((root) => {
    const trigger = root.querySelector(".menu-trigger");
    trigger.addEventListener("click", (e) => {
      e.stopPropagation();
      const wasOpen = root.classList.contains("open");
      closeAllMenus();
      if (!wasOpen) root.classList.add("open");
    });
  });
  document.addEventListener("click", closeAllMenus);
}

function closeAllMenus() {
  document.querySelectorAll(".menu-root.open").forEach((m) => m.classList.remove("open"));
}

function updateClock() {
  const now = new Date();
  $("menubar-clock").textContent = now.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}

// MARK: - Classic Modal Alert / Prompt Dialogs

function showModalDialog({ title, heading, body, icon = "note32", okLabel = "OK", cancelLabel = "Cancel", showCancel = true, promptDefault = null }) {
  return new Promise((resolve) => {
    const backdrop = $("modal-backdrop");
    const dlg = $("dlg-alert");
    $("dlg-login").hidden = true;
    $("dlg-volume").hidden = true;

    $("dlg-alert-title").textContent = title;
    $("dlg-alert-heading").textContent = heading;
    $("dlg-alert-body").textContent = body;
    $("dlg-alert-icon").innerHTML = CLASSIC_ICONS[icon] || CLASSIC_ICONS.note32;
    $("btn-alert-ok").textContent = okLabel;
    $("btn-alert-cancel").textContent = cancelLabel;
    $("btn-alert-cancel").hidden = !showCancel;

    const input = $("dlg-alert-input");
    if (promptDefault !== null) {
      input.hidden = false;
      input.value = promptDefault;
    } else {
      input.hidden = true;
      input.value = "";
    }

    backdrop.hidden = false;
    dlg.hidden = false;
    if (!input.hidden) {
      input.focus();
      input.select();
    } else {
      $("btn-alert-ok").focus();
    }

    const cleanup = (result) => {
      backdrop.hidden = true;
      dlg.hidden = true;
      $("btn-alert-ok").onclick = null;
      $("btn-alert-cancel").onclick = null;
      input.onkeydown = null;
      resolve(result);
    };

    $("btn-alert-ok").onclick = () => cleanup(promptDefault !== null ? input.value.trim() : true);
    $("btn-alert-cancel").onclick = () => cleanup(null);
    input.onkeydown = (e) => {
      if (e.key === "Enter") cleanup(input.value.trim());
      else if (e.key === "Escape") cleanup(null);
    };
  });
}

// MARK: - Transport & Engine Lifecycle (WASM WebSocket Bridge + Local Two-Station Demo)

function teardownStations() {
  if (state.ws) {
    try { state.ws.close(); } catch {}
    state.ws = null;
  }
  state.wsConnected = false;
  if (state.clientStation) {
    state.clientStation.close();
    state.clientStation = null;
  }
  if (state.demoServerStation) {
    state.demoServerStation.close();
    state.demoServerStation = null;
  }
  state.afpClient = null;
}

async function activateLinkMode(mode) {
  teardownStations();
  state.linkMode = mode;
  state.session = null;
  state.volume = null;
  state.entries = [];
  state.servers = [];
  state.selectedServerIndex = -1;
  $("mode-radio-ws").checked = mode === "ws";
  $("mode-radio-demo").checked = mode === "demo";
  $("ws-url-input").disabled = mode !== "ws";
  $("chooser-mac").textContent = `MAC ${formatMAC(state.localMAC)}`;

  if (mode === "demo") {
    await startLocalTwoStationDemo();
  } else {
    await startWebSocketBridgeMode();
  }
  await refreshChooserServers();
}

async function startLocalTwoStationDemo() {
  if (state.wasmModule) {
    // True in-browser Two-Station WASM switch: Station S (AFPServer) ↔ Station C (Client)
    const serverMAC = new Uint8Array([0x02, 0x41, 0x54, 0xde, 0x00, 0x01]);
    const clientMAC = state.localMAC;
    const volumes = createDemoVolumes();
    const volumeHost = new DemoVolumeHost(volumes);

    let stationS = null;
    let stationC = null;
    stationS = new WasmStation(state.wasmModule, {
      mac: serverMAC,
      volumeHost,
      onSendFrame: (frame) => stationC?.receiveFrame(frame),
    });
    stationC = new WasmStation(state.wasmModule, {
      mac: clientMAC,
      onSendFrame: (frame) => stationS?.receiveFrame(frame),
    });

    const w = new RecordWriter()
      .str("Macintosh Quadra 840AV")
      .u16(volumes.length);
    for (const v of volumes) {
      w.u16(v.volumeID).u8(v.readOnly ? 1 : 0).str(v.name);
    }
    await stationS.request(OP.serverStart, w.done());

    state.demoServerStation = stationS;
    state.clientStation = stationC;
    state.afpClient = new WasmAFPClient(stationC);

    $("menubar-engine").textContent = "Engine: AfterTalkEmbed.wasm";
    $("menubar-link").textContent = "Link: Two-Station WASM";
    $("bridge-status-text").textContent = "Two live AfterTalkEmbed.wasm stations running locally in browser.";
  } else {
    state.afpClient = new LocalDemoClient();
    $("menubar-engine").textContent = "Engine: Demo Simulator";
    $("menubar-link").textContent = "Link: Local Two-Station Demo";
    $("bridge-status-text").textContent = "Local Two-Station Demo active (build Embed/build.sh to enable live WASM).";
  }
}

async function startWebSocketBridgeMode() {
  const wsURL = $("ws-url-input").value.trim() || defaultWebSocketURL();
  $("ws-url-input").value = wsURL;

  if (!state.wasmModule) {
    $("menubar-engine").textContent = "Engine: WASM Not Built";
    $("menubar-link").textContent = "Link: WebSocket (WASM Needed)";
    $("bridge-status-text").textContent = "AfterTalkEmbed.wasm not found at /AfterTalkEmbed.wasm. Run Embed/build.sh or switch to Local Two-Station Demo.";
    return;
  }

  $("menubar-engine").textContent = "Engine: AfterTalkEmbed.wasm";
  $("menubar-link").textContent = "Link: Connecting…";
  $("bridge-status-text").textContent = `Connecting WebSocket to ${wsURL}…`;

  await new Promise((resolve) => {
    const ws = new WebSocket(wsURL);
    ws.binaryType = "arraybuffer";
    state.ws = ws;

    const station = new WasmStation(state.wasmModule, {
      mac: state.localMAC,
      onSendFrame: (frame) => {
        if (ws.readyState === WebSocket.OPEN) {
          ws.send(frame);
        }
      },
      onSessionLost: () => {
        $("finder-status").textContent = "AFP session lost — reconnect from Chooser.";
      },
    });
    state.clientStation = station;
    state.afpClient = new WasmAFPClient(station);

    let settled = false;
    const finish = () => {
      if (!settled) {
        settled = true;
        resolve();
      }
    };

    ws.onopen = () => {
      state.wsConnected = true;
      const modeName = state.bridgeStatus?.mode ? ` (${state.bridgeStatus.mode})` : "";
      $("menubar-link").textContent = `Link: WS Connected${modeName}`;
      $("bridge-status-text").textContent = `Connected to ${wsURL}${modeName}.`;
      finish();
    };
    ws.onmessage = (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        station.receiveFrame(new Uint8Array(ev.data));
      }
    };
    ws.onerror = () => {
      state.wsConnected = false;
      $("menubar-link").textContent = "Link: WS Error";
      $("bridge-status-text").textContent = `WebSocket error connecting to ${wsURL}.`;
      finish();
    };
    ws.onclose = () => {
      state.wsConnected = false;
      $("menubar-link").textContent = "Link: Disconnected";
      finish();
    };
  });
}

// MARK: - Chooser Discovery, Login & Volume Picker

async function refreshChooserServers() {
  const tbody = $("chooser-server-tbody");
  $("btn-chooser-connect").disabled = true;
  state.servers = [];
  state.selectedServerIndex = -1;

  if (!state.afpClient) {
    tbody.innerHTML = `<tr><td colspan="3" class="empty-cell">No AppleTalk station active. Switch to Local Two-Station Demo or build AfterTalkEmbed.wasm.</td></tr>`;
    return;
  }

  tbody.innerHTML = `<tr><td colspan="3" class="empty-cell">Broadcasting NBP lookup (=:AFPServer@*)…</td></tr>`;
  $("chooser-status").textContent = "Looking up AppleShare servers via NBP…";

  try {
    const found = await state.afpClient.discover(1500, "AFPServer");
    state.servers = found;
    renderChooserServers();
    $("chooser-status").textContent = found.length > 0
      ? `Found ${found.length} AppleShare server${found.length === 1 ? "" : "s"}. Select one and click OK.`
      : "No AFPServer entities answered NBP lookup.";
  } catch (err) {
    tbody.innerHTML = `<tr><td colspan="3" class="empty-cell">${escapeHTML(err.message)}</td></tr>`;
    $("chooser-status").textContent = `Discovery error: ${err.message}`;
  }
}

function renderChooserServers() {
  const tbody = $("chooser-server-tbody");
  if (state.servers.length === 0) {
    tbody.innerHTML = `<tr><td colspan="3" class="empty-cell">No AppleShare servers discovered on this segment.</td></tr>`;
    $("btn-chooser-connect").disabled = true;
    return;
  }

  tbody.innerHTML = state.servers
    .map((s, idx) => `
      <tr data-server-idx="${idx}" class="${idx === state.selectedServerIndex ? "selected" : ""}">
        <td>${escapeHTML(s.object)}</td>
        <td class="col-addr">${s.network}.${s.node}.${s.socket}</td>
        <td class="col-zone">${escapeHTML(s.zone)}</td>
      </tr>
    `)
    .join("");

  tbody.querySelectorAll("tr[data-server-idx]").forEach((row) => {
    row.addEventListener("click", () => {
      state.selectedServerIndex = Number(row.dataset.serverIdx);
      renderChooserServers();
      $("btn-chooser-connect").disabled = false;
    });
    row.addEventListener("dblclick", () => {
      state.selectedServerIndex = Number(row.dataset.serverIdx);
      renderChooserServers();
      openLoginDialogForSelectedServer();
    });
  });

  $("btn-chooser-connect").disabled = state.selectedServerIndex < 0;
}

async function openLoginDialogForSelectedServer() {
  const server = state.servers[state.selectedServerIndex];
  if (!server || !state.afpClient) return;

  $("chooser-status").textContent = `Connecting to ${server.object} (${server.network}.${server.node}.${server.socket})…`;
  let conn;
  try {
    conn = await state.afpClient.connect(server);
  } catch (err) {
    await showModalDialog({
      title: "AppleShare",
      heading: `Could not connect to "${server.object}"`,
      body: err.message,
      icon: "stop32",
      showCancel: false,
    });
    return;
  }

  // Show authentic AppleShare Login dialog
  const backdrop = $("modal-backdrop");
  const dlg = $("dlg-login");
  $("dlg-alert").hidden = true;
  $("dlg-volume").hidden = true;
  $("dlg-login-server").textContent = conn.name || server.object;
  $("dlg-login-info").textContent = `${conn.versions[0] || "AFP 2.1"} · ${conn.machine || "Macintosh"} (${server.network}.${server.node})`;
  $("dlg-login-error").hidden = true;
  $("auth-guest").checked = true;
  syncAuthFields();

  backdrop.hidden = false;
  dlg.hidden = false;

  $("btn-login-cancel").onclick = async () => {
    backdrop.hidden = true;
    dlg.hidden = true;
    await state.afpClient.disconnect(conn.handle);
  };

  $("btn-login-connect").onclick = async () => {
    const isGuest = $("auth-guest").checked;
    const uam = isGuest ? 0 : Number($("auth-uam").value);
    const username = isGuest ? "" : $("auth-username").value.trim();
    const password = isGuest ? "" : $("auth-password").value;
    $("dlg-login-error").hidden = true;
    $("btn-login-connect").disabled = true;

    try {
      await state.afpClient.login(conn.handle, { uam, username, password });
      const volumes = await state.afpClient.listVolumes(conn.handle);
      dlg.hidden = true;
      state.session = { handle: conn.handle, server, info: conn };
      await openVolumePickerDialog(volumes);
    } catch (err) {
      $("dlg-login-error").textContent = err.message;
      $("dlg-login-error").hidden = false;
    } finally {
      $("btn-login-connect").disabled = false;
    }
  };
}

function syncAuthFields() {
  const disabled = $("auth-guest").checked;
  $("auth-username").disabled = disabled;
  $("auth-password").disabled = disabled;
  $("auth-uam").disabled = disabled;
}

async function openVolumePickerDialog(volumes) {
  const backdrop = $("modal-backdrop");
  const dlg = $("dlg-volume");
  const tbody = $("dlg-vol-tbody");
  $("dlg-vol-server").textContent = state.session?.info?.name || "AppleShare Server";
  let selectedIdx = volumes.length > 0 ? 0 : -1;

  const renderVols = () => {
    tbody.innerHTML = volumes
      .map((v, idx) => `
        <tr data-vol-idx="${idx}" class="${idx === selectedIdx ? "selected" : ""}">
          <td>${escapeHTML(v.name)}${v.hasPassword ? " (Password)" : ""}</td>
        </tr>
      `)
      .join("");
    tbody.querySelectorAll("tr[data-vol-idx]").forEach((row) => {
      row.addEventListener("click", () => {
        selectedIdx = Number(row.dataset.volIdx);
        renderVols();
      });
      row.addEventListener("dblclick", () => {
        selectedIdx = Number(row.dataset.volIdx);
        mountSelectedVolume();
      });
    });
    $("btn-vol-open").disabled = selectedIdx < 0;
  };

  const mountSelectedVolume = async () => {
    if (selectedIdx < 0 || !state.session) return;
    const picked = volumes[selectedIdx];
    try {
      const vol = await state.afpClient.openVolume(state.session.handle, picked.name);
      backdrop.hidden = true;
      dlg.hidden = true;
      state.volume = vol;
      state.pathStack = [{ dirID: 2, name: vol.name }];
      $("desk-volume-label").textContent = vol.name;
      $("desk-volume-icon").hidden = false;
      focusWindow($("win-finder"));
      await refreshFinderDirectory();
    } catch (err) {
      await showModalDialog({
        title: "AppleShare",
        heading: `Unable to mount "${picked.name}"`,
        body: err.message,
        icon: "stop32",
        showCancel: false,
      });
    }
  };

  renderVols();
  backdrop.hidden = false;
  dlg.hidden = false;
  $("btn-vol-open").onclick = mountSelectedVolume;
  $("btn-vol-cancel").onclick = () => {
    backdrop.hidden = true;
    dlg.hidden = true;
  };
}

// MARK: - Platinum Finder Browser

function currentDir() {
  return state.pathStack[state.pathStack.length - 1] || null;
}

function selectedEntry() {
  return state.entries.find((e) => e.nodeID === state.selectedNodeID) || null;
}

async function refreshFinderDirectory() {
  if (!state.session || !state.volume || !state.afpClient) return;
  const dir = currentDir();
  if (!dir) return;

  $("finder-title").textContent = dir.name;
  $("finder-path-label").textContent = state.pathStack.map((p) => p.name).join(" : ");
  $("btn-nav-up").disabled = state.pathStack.length <= 1;
  $("finder-server-label").textContent = `${state.session.info.name} (${state.session.server.network}.${state.session.server.node})`;
  $("finder-status").textContent = `Enumerating "${dir.name}"…`;

  try {
    state.entries = await state.afpClient.enumerate(state.session.handle, state.volume.volumeID, dir.dirID);
    state.selectedNodeID = null;
    renderFinderList();
    const freeStr = state.volume.bytesFree ? `, ${formatBytes(state.volume.bytesFree)} available` : "";
    $("finder-capacity").textContent = `${state.entries.length} item${state.entries.length === 1 ? "" : "s"}${freeStr}`;
    $("finder-status").textContent = `Ready. ${state.volume.attributes & 1 ? "(Read-only volume)" : "Drag files onto this window to upload."}`;
  } catch (err) {
    $("finder-status").textContent = `Error: ${err.message}`;
  }
}

function sortedEntries() {
  const list = [...state.entries];
  const dirMul = state.sortAsc ? 1 : -1;
  list.sort((a, b) => {
    if (state.sortKey === "size") return ((a.dataLength + a.resourceLength) - (b.dataLength + b.resourceLength)) * dirMul;
    if (state.sortKey === "kind") return itemKind(a).localeCompare(itemKind(b)) * dirMul;
    if (state.sortKey === "modified") return (a.modified - b.modified) * dirMul;
    return a.name.localeCompare(b.name, undefined, { sensitivity: "base" }) * dirMul;
  });
  return list;
}

function renderFinderList() {
  const tbody = $("finder-tbody");
  const list = sortedEntries();

  if (list.length === 0) {
    tbody.innerHTML = `<tr><td colspan="6" class="empty-cell">This folder is empty.</td></tr>`;
    syncFinderButtons();
    return;
  }

  tbody.innerHTML = list
    .map((e) => {
      const sel = e.nodeID === state.selectedNodeID ? "selected" : "";
      const sizeText = e.isDirectory ? `${e.offspring} items` : formatBytes(e.dataLength);
      const rsrcText = e.isDirectory ? "—" : (e.resourceLength > 0 ? formatBytes(e.resourceLength) : "—");
      return `
        <tr data-node-id="${e.nodeID}" class="${sel}">
          <td><span class="finder-name-cell">${itemIconHTML(e)}<span>${escapeHTML(e.name)}</span></span></td>
          <td class="col-size">${sizeText}</td>
          <td class="col-kind">${escapeHTML(itemKind(e))}</td>
          <td class="col-type">${escapeHTML(itemTypeCreator(e))}</td>
          <td class="col-rsrc">${rsrcText}</td>
          <td class="col-date">${escapeHTML(formatAFPDate(e.modified))}</td>
        </tr>
      `;
    })
    .join("");

  tbody.querySelectorAll("tr[data-node-id]").forEach((row) => {
    row.addEventListener("click", () => {
      state.selectedNodeID = Number(row.dataset.nodeId);
      renderFinderList();
    });
    row.addEventListener("dblclick", () => {
      const entry = state.entries.find((x) => x.nodeID === Number(row.dataset.nodeId));
      if (!entry) return;
      if (entry.isDirectory) {
        state.pathStack.push({ dirID: entry.nodeID, name: entry.name });
        refreshFinderDirectory();
      } else if (entry.resourceLength > 0) {
        openResourceInspectorForEntry(entry);
      } else {
        downloadSelectedFile();
      }
    });
  });

  syncFinderButtons();
}

function syncFinderButtons() {
  const entry = selectedEntry();
  const readOnly = Boolean(state.volume && (state.volume.attributes & 1));
  const mounted = Boolean(state.session && state.volume);

  $("btn-new-folder").disabled = !mounted || readOnly;
  $("btn-upload").disabled = !mounted || readOnly;
  $("btn-download").disabled = !mounted || !entry || entry.isDirectory;
  $("btn-inspect-rsrc").disabled = !mounted || !entry || entry.isDirectory;
  $("btn-rename").disabled = !mounted || !entry || readOnly;
  $("btn-delete").disabled = !mounted || !entry || readOnly;
}

// MARK: - Finder File Operations (Upload, Download, New Folder, Rename, Delete)

async function uploadBrowserFiles(fileList) {
  if (!state.session || !state.volume || !fileList?.length) return;
  const dir = currentDir();
  for (const file of fileList) {
    $("finder-status").textContent = `Uploading "${file.name}"…`;
    try {
      const raw = new Uint8Array(await file.arrayBuffer());
      const macBin = parseMacBinary(raw);
      if (macBin) {
        await state.afpClient.writeFile(
          state.session.handle,
          state.volume.volumeID,
          dir.dirID,
          macBin.name.slice(0, 31),
          macBin.dataFork,
          macBin.resourceFork,
          macBin.finderInfo
        );
        $("finder-status").textContent = `Uploaded MacBinary "${macBin.name}" (data ${formatBytes(macBin.dataFork.length)}, rsrc ${formatBytes(macBin.resourceFork.length)}).`;
      } else {
        const cleanName = file.name.replaceAll(":", "-").slice(0, 31) || "Untitled";
        await state.afpClient.writeFile(
          state.session.handle,
          state.volume.volumeID,
          dir.dirID,
          cleanName,
          raw,
          null,
          null
        );
        $("finder-status").textContent = `Uploaded "${cleanName}" (${formatBytes(raw.length)}).`;
      }
    } catch (err) {
      await showModalDialog({
        title: "Upload Error",
        heading: `Could not upload "${file.name}"`,
        body: err.message,
        icon: "stop32",
        showCancel: false,
      });
    }
  }
  await refreshFinderDirectory();
}

async function downloadSelectedFile() {
  const entry = selectedEntry();
  if (!entry || entry.isDirectory || !state.session || !state.volume) return;
  const dir = currentDir();
  $("finder-status").textContent = `Downloading "${entry.name}"…`;
  try {
    const data = await state.afpClient.readFork(state.session.handle, state.volume.volumeID, dir.dirID, entry.name, false);
    const blob = new Blob([data], { type: "application/octet-stream" });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = entry.name;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 5000);
    $("finder-status").textContent = `Downloaded "${entry.name}" (${formatBytes(data.length)}).`;
  } catch (err) {
    await showModalDialog({
      title: "Download Error",
      heading: `Could not download "${entry.name}"`,
      body: err.message,
      icon: "stop32",
      showCancel: false,
    });
  }
}

async function createNewFolderPrompt() {
  if (!state.session || !state.volume) return;
  const name = await showModalDialog({
    title: "New Folder",
    heading: "Create a new folder",
    body: "Enter a name for the new folder (1–31 MacRoman characters):",
    icon: "note32",
    okLabel: "Create",
    promptDefault: "untitled folder",
  });
  if (!name) return;
  try {
    await state.afpClient.createDirectory(state.session.handle, state.volume.volumeID, currentDir().dirID, name);
    await refreshFinderDirectory();
  } catch (err) {
    await showModalDialog({
      title: "New Folder",
      heading: `Could not create "${name}"`,
      body: err.message,
      icon: "caution32",
      showCancel: false,
    });
  }
}

async function renameSelectedPrompt() {
  const entry = selectedEntry();
  if (!entry || !state.session || !state.volume) return;
  const newName = await showModalDialog({
    title: "Rename",
    heading: `Rename "${entry.name}"`,
    body: "Enter the new Classic Mac name:",
    icon: "note32",
    okLabel: "Rename",
    promptDefault: entry.name,
  });
  if (!newName || newName === entry.name) return;
  try {
    await state.afpClient.renameItem(state.session.handle, state.volume.volumeID, currentDir().dirID, entry.name, newName);
    await refreshFinderDirectory();
  } catch (err) {
    await showModalDialog({
      title: "Rename",
      heading: `Could not rename "${entry.name}"`,
      body: err.message,
      icon: "caution32",
      showCancel: false,
    });
  }
}

async function deleteSelectedPrompt() {
  const entry = selectedEntry();
  if (!entry || !state.session || !state.volume) return;
  const confirmed = await showModalDialog({
    title: "Confirm Delete",
    heading: `Delete "${entry.name}" permanently?`,
    body: entry.isDirectory
      ? "The folder must be empty before it can be removed from the AFP volume."
      : "This item will be removed from the remote AFP volume immediately.",
    icon: "caution32",
    okLabel: "Delete",
  });
  if (!confirmed) return;
  try {
    await state.afpClient.deleteItem(state.session.handle, state.volume.volumeID, currentDir().dirID, entry.name);
    await refreshFinderDirectory();
  } catch (err) {
    await showModalDialog({
      title: "Delete Error",
      heading: `Could not delete "${entry.name}"`,
      body: err.message,
      icon: "stop32",
      showCancel: false,
    });
  }
}

// MARK: - ResEdit-Style Resource Fork Inspector

async function openResourceInspectorForEntry(entry) {
  if (!entry || entry.isDirectory || !state.session || !state.volume) return;
  focusWindow($("win-inspector"));
  $("inspector-title").textContent = `Resource Inspector — ${entry.name}`;
  $("inspector-file-meta").textContent = `${entry.name} · ${itemTypeCreator(entry)} · Data: ${formatBytes(entry.dataLength)} · Rsrc: ${formatBytes(entry.resourceLength)}`;
  $("inspector-preview-body").innerHTML = `<div class="empty-cell">Reading resource fork via AFP…</div>`;

  if (entry.resourceLength === 0) {
    state.inspectorFile = entry;
    state.inspectorResources = [];
    state.inspectorSelectedType = null;
    state.inspectorSelectedIndex = -1;
    renderInspectorPanes();
    $("inspector-preview-body").innerHTML = `<div class="empty-cell">This file has an empty resource fork (0 bytes).</div>`;
    return;
  }

  try {
    const rawRsrc = await state.afpClient.readFork(
      state.session.handle,
      state.volume.volumeID,
      currentDir().dirID,
      entry.name,
      true
    );
    const parsed = parseResourceFork(rawRsrc);
    state.inspectorFile = entry;
    state.inspectorResources = parsed ?? [];
    const types = [...new Set(state.inspectorResources.map((r) => r.type))].sort();
    state.inspectorSelectedType = types[0] ?? null;
    state.inspectorSelectedIndex = types.length > 0 ? 0 : -1;
    renderInspectorPanes();
  } catch (err) {
    $("inspector-preview-body").innerHTML = `<div class="empty-cell">Failed to read resource fork: ${escapeHTML(err.message)}</div>`;
  }
}

function renderInspectorPanes() {
  const resources = state.inspectorResources;
  $("inspector-count-meta").textContent = `${resources.length} resource${resources.length === 1 ? "" : "s"}`;

  // Group by 4CC type
  const byType = new Map();
  for (const r of resources) {
    if (!byType.has(r.type)) byType.set(r.type, []);
    byType.get(r.type).push(r);
  }
  const types = [...byType.keys()].sort();

  const typeTbody = $("inspector-type-tbody");
  if (types.length === 0) {
    typeTbody.innerHTML = `<tr><td class="empty-cell">No resources</td></tr>`;
    $("inspector-id-tbody").innerHTML = `<tr><td colspan="3" class="empty-cell">—</td></tr>`;
    return;
  }

  typeTbody.innerHTML = types
    .map((t) => `
      <tr data-rsrc-type="${escapeHTML(t)}" class="${t === state.inspectorSelectedType ? "selected" : ""}">
        <td><strong>${escapeHTML(t)}</strong> (${byType.get(t).length})</td>
      </tr>
    `)
    .join("");

  typeTbody.querySelectorAll("tr[data-rsrc-type]").forEach((row) => {
    row.addEventListener("click", () => {
      state.inspectorSelectedType = row.dataset.rsrcType;
      state.inspectorSelectedIndex = 0;
      renderInspectorPanes();
    });
  });

  const items = byType.get(state.inspectorSelectedType) || [];
  const idTbody = $("inspector-id-tbody");
  idTbody.innerHTML = items
    .map((item, idx) => `
      <tr data-rsrc-idx="${idx}" class="${idx === state.inspectorSelectedIndex ? "selected" : ""}">
        <td>${item.id}</td>
        <td>${escapeHTML(item.name || "—")}</td>
        <td class="col-size">${item.data.length}</td>
      </tr>
    `)
    .join("");

  idTbody.querySelectorAll("tr[data-rsrc-idx]").forEach((row) => {
    row.addEventListener("click", () => {
      state.inspectorSelectedIndex = Number(row.dataset.rsrcIdx);
      renderInspectorPanes();
    });
  });

  const active = items[state.inspectorSelectedIndex];
  if (active) {
    renderResourcePreview(active, resources);
  } else {
    $("inspector-preview-body").innerHTML = `<div class="empty-cell">Select a resource ID to inspect.</div>`;
  }
}

function renderResourcePreview(res, allResources) {
  const host = $("inspector-preview-body");
  $("inspector-preview-header").textContent = `'${res.type}' ID ${res.id}${res.name ? ` — "${res.name}"` : ""} (${res.data.length} bytes)`;
  host.innerHTML = "";

  // Rich type-specific preview before Hex dump
  if (res.type === "ICN#" || res.type === "icl8") {
    const title = document.createElement("div");
    title.className = "rsrc-section-title";
    title.textContent = res.type === "icl8" ? "32×32 8-Bit Classic Mac Color Icon (icl8)" : "32×32 1-Bit Monochrome Icon & Mask (ICN#)";
    host.appendChild(title);

    const stage = document.createElement("div");
    stage.className = "rsrc-icon-stage";
    const frame = document.createElement("div");
    frame.className = "rsrc-canvas-frame";
    const canvas = document.createElement("canvas");
    canvas.width = 32;
    canvas.height = 32;
    canvas.style.width = "64px";
    canvas.style.height = "64px";
    const ctx = canvas.getContext("2d");
    const maskRes = allResources.find((r) => r.type === "ICN#" && r.id === res.id);
    const rgba = res.type === "icl8" ? decodeICL8(res.data, maskRes?.data ?? null) : decodeICNSharp(res.data);
    if (rgba) {
      ctx.putImageData(new ImageData(rgba, 32, 32), 0, 0);
    }
    frame.appendChild(canvas);
    stage.appendChild(frame);

    const meta = document.createElement("div");
    meta.innerHTML = `<div><strong>Dimensions:</strong> 32 × 32 px (shown at 2×)</div><div><strong>Bytes:</strong> ${res.data.length}</div>`;
    stage.appendChild(meta);
    host.appendChild(stage);
  } else if (res.type === "STR#") {
    const strings = decodeSTRList(res.data);
    const title = document.createElement("div");
    title.className = "rsrc-section-title";
    title.textContent = `String List (${strings.length} entries)`;
    host.appendChild(title);

    const tbl = document.createElement("table");
    tbl.className = "rsrc-kv";
    tbl.innerHTML = strings.map((s, i) => `<tr><th>#${i + 1}:</th><td>${escapeHTML(s)}</td></tr>`).join("");
    host.appendChild(tbl);
  } else if (res.type === "STR ") {
    const title = document.createElement("div");
    title.className = "rsrc-section-title";
    title.textContent = "Pascal String (STR )";
    host.appendChild(title);
    const box = document.createElement("div");
    box.className = "rsrc-text-box";
    box.textContent = decodeSTR(res.data);
    host.appendChild(box);
  } else if (res.type === "TEXT") {
    const title = document.createElement("div");
    title.className = "rsrc-section-title";
    title.textContent = "MacRoman Text (TEXT)";
    host.appendChild(title);
    const box = document.createElement("div");
    box.className = "rsrc-text-box";
    box.textContent = decodeMacRoman(res.data).replaceAll("\r", "\n");
    host.appendChild(box);
  } else if (res.type === "vers") {
    const v = decodeVers(res.data);
    if (v) {
      const title = document.createElement("div");
      title.className = "rsrc-section-title";
      title.textContent = "Classic Mac Version Resource (vers)";
      host.appendChild(title);
      const tbl = document.createElement("table");
      tbl.className = "rsrc-kv";
      tbl.innerHTML = `
        <tr><th>Version:</th><td>${escapeHTML(v.numeric)}</td></tr>
        <tr><th>Short String:</th><td>${escapeHTML(v.shortStr)}</td></tr>
        <tr><th>Long String:</th><td>${escapeHTML(v.longStr)}</td></tr>
      `;
      host.appendChild(tbl);
    }
  } else if (res.type === "snd ") {
    const snd = decodeMacSound(res.data);
    if (snd) {
      const title = document.createElement("div");
      title.className = "rsrc-section-title";
      title.textContent = `Classic Mac Sound Resource (Format ${snd.format})`;
      host.appendChild(title);

      const wave = document.createElement("canvas");
      wave.width = 300;
      wave.height = 54;
      wave.style.border = "1px solid #000";
      wave.style.background = "#fff";
      const ctx = wave.getContext("2d");
      ctx.strokeStyle = "#6666cc";
      ctx.beginPath();
      const step = Math.max(1, Math.floor(snd.samples.length / wave.width));
      for (let x = 0; x < wave.width; x++) {
        const sample = snd.samples[Math.min(snd.samples.length - 1, x * step)] ?? 128;
        const y = 27 - ((sample - 128) / 128) * 23;
        if (x === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.stroke();
      host.appendChild(wave);

      const ctrl = document.createElement("div");
      ctrl.className = "rsrc-audio-controls";
      const playBtn = document.createElement("button");
      playBtn.type = "button";
      playBtn.className = "mac-btn mac-btn-sm";
      playBtn.textContent = "Play Sound";
      playBtn.onclick = () => playMacSound(snd);
      ctrl.appendChild(playBtn);
      const info = document.createElement("span");
      info.textContent = `${snd.sampleRate} Hz · 8-bit Mono · ${snd.durationSeconds.toFixed(2)}s`;
      ctrl.appendChild(info);
      host.appendChild(ctrl);
    }
  } else if (res.type === "PICT") {
    const pict = decodePICTHeader(res.data);
    if (pict) {
      const title = document.createElement("div");
      title.className = "rsrc-section-title";
      title.textContent = `QuickDraw PICT v${pict.version}`;
      host.appendChild(title);
      const tbl = document.createElement("table");
      tbl.className = "rsrc-kv";
      tbl.innerHTML = `
        <tr><th>Dimensions:</th><td>${pict.width} × ${pict.height} pt</td></tr>
        <tr><th>Frame Rect:</th><td>(${pict.rect.left}, ${pict.rect.top}, ${pict.rect.right}, ${pict.rect.bottom})</td></tr>
      `;
      host.appendChild(tbl);
    }
  }

  // Raw Hex + ASCII dump for every resource
  const hexTitle = document.createElement("div");
  hexTitle.className = "rsrc-section-title";
  hexTitle.textContent = "Raw Resource Data (Hex / ASCII)";
  host.appendChild(hexTitle);

  const pre = document.createElement("pre");
  pre.className = "rsrc-hex";
  pre.textContent = formatHexDump(res.data, 512);
  host.appendChild(pre);
}

function playMacSound(snd) {
  const AudioCtx = window.AudioContext || window.webkitAudioContext;
  if (!AudioCtx) return;
  const ctx = new AudioCtx();
  const buf = ctx.createBuffer(1, snd.samples.length, snd.sampleRate);
  const channel = buf.getChannelData(0);
  for (let i = 0; i < snd.samples.length; i++) {
    channel[i] = (snd.samples[i] - 128) / 128;
  }
  const src = ctx.createBufferSource();
  src.buffer = buf;
  src.connect(ctx.destination);
  src.start();
}

function escapeHTML(str) {
  return String(str)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

// MARK: - Event Wiring & Bootstrap

function bindEvents() {
  // Menu actions & desktop icon actions
  document.addEventListener("click", async (e) => {
    const actionEl = e.target.closest("[data-action]");
    if (!actionEl) return;
    closeAllMenus();
    switch (actionEl.dataset.action) {
      case "about":
        await showModalDialog({
          title: "About AfterTalk Web",
          heading: "AfterTalk Web Client (Classic Mac OS 9 Platinum)",
          body: "Pure Swift AppleTalk / AFP 2.1 compiled to AfterTalkEmbed.wasm, bridged over RFC 6455 binary WebSockets to LToUDP, AURP, or a local Virtual Ethernet Hub.",
          icon: "appleshare32",
          showCancel: false,
        });
        break;
      case "open-chooser":
        focusWindow($("win-chooser"));
        break;
      case "open-finder":
        focusWindow($("win-finder"));
        break;
      case "open-inspector":
        focusWindow($("win-inspector"));
        break;
      case "refresh-servers":
        focusWindow($("win-chooser"));
        await refreshChooserServers();
        break;
      case "mode-ws":
        await activateLinkMode("ws");
        break;
      case "mode-demo":
        await activateLinkMode("demo");
        break;
      case "disconnect":
        if (state.session && state.afpClient) {
          await state.afpClient.disconnect(state.session.handle);
        }
        state.session = null;
        state.volume = null;
        state.entries = [];
        $("desk-volume-icon").hidden = true;
        renderFinderList();
        $("finder-status").textContent = "Disconnected.";
        break;
      case "new-folder":
        await createNewFolderPrompt();
        break;
      case "upload":
        $("file-upload-input").click();
        break;
      case "download":
        await downloadSelectedFile();
        break;
      case "inspect-selected":
        if (selectedEntry()) await openResourceInspectorForEntry(selectedEntry());
        break;
      case "rename-selected":
        await renameSelectedPrompt();
        break;
      case "delete-selected":
        await deleteSelectedPrompt();
        break;
    }
  });

  // Chooser controls
  $("mode-radio-ws").addEventListener("change", () => activateLinkMode("ws"));
  $("mode-radio-demo").addEventListener("change", () => activateLinkMode("demo"));
  $("btn-chooser-refresh").addEventListener("click", refreshChooserServers);
  $("btn-chooser-connect").addEventListener("click", openLoginDialogForSelectedServer);

  // Login radio buttons
  $("auth-guest").addEventListener("change", syncAuthFields);
  $("auth-user").addEventListener("change", syncAuthFields);

  // Finder controls
  $("btn-nav-up").addEventListener("click", () => {
    if (state.pathStack.length > 1) {
      state.pathStack.pop();
      refreshFinderDirectory();
    }
  });
  $("btn-new-folder").addEventListener("click", createNewFolderPrompt);
  $("btn-upload").addEventListener("click", () => $("file-upload-input").click());
  $("file-upload-input").addEventListener("change", (e) => {
    uploadBrowserFiles(e.target.files);
    e.target.value = "";
  });
  $("btn-download").addEventListener("click", downloadSelectedFile);
  $("btn-inspect-rsrc").addEventListener("click", () => {
    if (selectedEntry()) openResourceInspectorForEntry(selectedEntry());
  });
  $("btn-rename").addEventListener("click", renameSelectedPrompt);
  $("btn-delete").addEventListener("click", deleteSelectedPrompt);
  $("btn-finder-refresh").addEventListener("click", refreshFinderDirectory);

  // Column sorting
  document.querySelectorAll(".finder-table th.sortable").forEach((th) => {
    th.addEventListener("click", () => {
      const key = th.dataset.sort;
      if (state.sortKey === key) state.sortAsc = !state.sortAsc;
      else { state.sortKey = key; state.sortAsc = true; }
      document.querySelectorAll(".finder-table th.sortable").forEach((h) => h.classList.remove("sorted"));
      th.classList.add("sorted");
      renderFinderList();
    });
  });

  // Drag-and-drop file upload onto Finder window
  const dropzone = $("finder-dropzone");
  const overlay = $("drop-overlay");
  dropzone.addEventListener("dragover", (e) => {
    if (!state.session || !state.volume) return;
    e.preventDefault();
    overlay.hidden = false;
  });
  dropzone.addEventListener("dragleave", (e) => {
    if (!dropzone.contains(e.relatedTarget)) overlay.hidden = true;
  });
  dropzone.addEventListener("drop", (e) => {
    e.preventDefault();
    overlay.hidden = true;
    if (e.dataTransfer?.files?.length) {
      uploadBrowserFiles(e.dataTransfer.files);
    }
  });
}

async function bootstrap() {
  populateStaticIcons();
  initWindowManager();
  bindEvents();
  updateClock();
  setInterval(updateClock, 15000);

  $("ws-url-input").value = defaultWebSocketURL();

  // Probe bridge status and load `AfterTalkEmbed.wasm` in parallel
  const [statusResp, wasmMod] = await Promise.all([
    fetch("/api/status", { cache: "no-cache" }).then((r) => (r.ok ? r.json() : null)).catch(() => null),
    loadEmbedWasmModule("/AfterTalkEmbed.wasm"),
  ]);
  state.bridgeStatus = statusResp;
  state.wasmModule = wasmMod;

  // Auto-select WebSocket Bridge when WASM is built AND the bridge is serving an external uplink or embedded share;
  // otherwise launch straight into Local Two-Station Demo so the UI is immediately interactive.
  const preferWS = Boolean(wasmMod && statusResp && (statusResp.mode !== "hub" || statusResp.embeddedServerName));
  await activateLinkMode(preferWS ? "ws" : "demo");

  // Support optional ?demo-open=1 query param for instant Finder + Resource Inspector demonstration
  const params = new URLSearchParams(location.search);
  if (params.get("demo-open") === "1" && state.servers.length > 0) {
    state.selectedServerIndex = 0;
    renderChooserServers();
    const server = state.servers[0];
    const conn = await state.afpClient.connect(server);
    await state.afpClient.login(conn.handle, { uam: 0 });
    const vols = await state.afpClient.listVolumes(conn.handle);
    state.session = { handle: conn.handle, server, info: conn };
    if (vols.length > 0) {
      state.volume = await state.afpClient.openVolume(conn.handle, vols[0].name);
      state.pathStack = [{ dirID: 2, name: state.volume.name }];
      $("desk-volume-label").textContent = state.volume.name;
      $("desk-volume-icon").hidden = false;
      focusWindow($("win-finder"));
      await refreshFinderDirectory();
      if (params.get("inspect") === "1") {
        const appItem = state.entries.find((e) => e.name === "AfterTalk Browser") || state.entries.find((e) => e.resourceLength > 0);
        if (appItem) {
          state.selectedNodeID = appItem.nodeID;
          renderFinderList();
          await openResourceInspectorForEntry(appItem);
          const wantedType = params.get("rsrcType");
          if (wantedType && state.inspectorResources.some((r) => r.type === wantedType)) {
            state.inspectorSelectedType = wantedType;
            state.inspectorSelectedIndex = 0;
            renderInspectorPanes();
          }
        }
      }
    }
  }
}

bootstrap();
