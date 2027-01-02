// ui/network-popover.mjs
// Virtual Network Status popover (AppleTalk LAN switch ports & frame counters,
// Virtual TCP/IP gateway/DHCP/listeners, Wisp internet uplink presets, and P2P status).

import { WISP_PRESETS } from '../vnet/wisp.mjs';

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

export function createNetworkPopoverController({
  trayNetworkBtn,
  trayNetworkDot,
  networkPopoverEl,
  ethSwitch,
  vnetRouter,
  p2pBridge,
  persistence,
  manifest,
  getAfterTalkHost,
  onBeforeOpen,
}) {
  let isOpen = false;
  let isWispCustomExpanded = false;
  let refreshTimer = null;
  let activityClearTimer = null;
  let lastPulseAt = 0;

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

  function pulseActivity() {
    if (!trayNetworkDot) return;
    const now = performance.now();
    if (now - lastPulseAt < 180) return;
    lastPulseAt = now;
    trayNetworkDot.classList.add('is-activity');
    clearTimeout(activityClearTimer);
    activityClearTimer = setTimeout(() => {
      trayNetworkDot.classList.remove('is-activity');
    }, 150);
  }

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

  function updateIndicator() {
    const atStatus = getAfterTalkHost()?.getStatus() || null;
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

  function render() {
    updateIndicator();
    if (!isOpen) return;

    const atStatus = getAfterTalkHost()?.getStatus() || null;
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

  function onWispStateChange() {
    updateIndicator();
    if (isOpen) render();
  }

  function close() {
    if (!isOpen) return;
    isOpen = false;
    isWispCustomExpanded = false;
    if (refreshTimer) {
      clearInterval(refreshTimer);
      refreshTimer = null;
    }
    networkPopoverEl?.classList.add('hidden');
    trayNetworkBtn?.classList.remove('is-open');
    trayNetworkBtn?.setAttribute('aria-expanded', 'false');
    setWispError('');
  }

  function open() {
    if (!networkPopoverEl) return;
    onBeforeOpen?.();
    isOpen = true;
    networkPopoverEl.classList.remove('hidden');
    trayNetworkBtn?.classList.add('is-open');
    trayNetworkBtn?.setAttribute('aria-expanded', 'true');
    render();
    if (refreshTimer) clearInterval(refreshTimer);
    refreshTimer = setInterval(render, 500);
  }

  trayNetworkBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    if (isOpen) close();
    else open();
  });

  netWispOffBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    isWispCustomExpanded = false;
    setWispError('');
    vnetRouter.disableWisp();
    void persistence.setMeta('wisp', { disabled: true });
    render();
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
    render();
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
    render();
  });

  netWispCustomBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    isWispCustomExpanded = true;
    setWispError('');
    render();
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
    render();
  });

  return {
    open,
    close,
    isOpen: () => isOpen,
    render,
    updateIndicator,
    pulseActivity,
    onWispStateChange,
  };
}
