// ui/serial-popover.mjs
// WebSerial Hardware popover (ARAP Dial-In Modem & TashTalk LocalTalk UART bridge)
// and system tray serial activity indicator.

function formatByteCount(bytes) {
  const n = Math.max(0, Number(bytes) || 0);
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / (1024 * 1024)).toFixed(2)} MB`;
}

function isUserCancelledSerialError(err) {
  const name = String(err?.name || '');
  const msg = String(err?.message || '');
  return name === 'NotFoundError' || name === 'AbortError' || /no port selected|cancel/i.test(msg);
}

export function createSerialPopoverController({
  traySerialBtn,
  traySerialDot,
  serialPopoverEl,
  getWebSerial,
  onBeforeOpen,
}) {
  let isOpen = false;
  let refreshTimer = null;
  let activityClearTimer = null;
  let lastPulseAt = 0;
  let lastTrafficTotal = 0;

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

  function pulseActivity() {
    if (!traySerialDot) return;
    const now = performance.now();
    if (now - lastPulseAt < 180) return;
    lastPulseAt = now;
    traySerialDot.classList.add('is-activity');
    clearTimeout(activityClearTimer);
    activityClearTimer = setTimeout(() => {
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

  function updateIndicator() {
    const webSerial = getWebSerial?.();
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
    if (isConnected && trafficTotal > lastTrafficTotal) {
      pulseActivity();
    }
    lastTrafficTotal = trafficTotal;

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

  function render() {
    updateIndicator();
    if (!isOpen) return;

    const webSerial = getWebSerial?.();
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

  function close() {
    if (!isOpen) return;
    isOpen = false;
    if (refreshTimer) {
      clearInterval(refreshTimer);
      refreshTimer = null;
    }
    serialPopoverEl?.classList.add('hidden');
    traySerialBtn?.classList.remove('is-open');
    traySerialBtn?.setAttribute('aria-expanded', 'false');
    setSerialError(serialArapError, '');
    setSerialError(serialTashTalkError, '');
  }

  function open() {
    if (!serialPopoverEl) return;
    onBeforeOpen?.();
    isOpen = true;
    serialPopoverEl.classList.remove('hidden');
    traySerialBtn?.classList.add('is-open');
    traySerialBtn?.setAttribute('aria-expanded', 'true');
    render();
    if (refreshTimer) clearInterval(refreshTimer);
    refreshTimer = setInterval(render, 500);
  }

  traySerialBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    if (isOpen) close();
    else open();
  });

  serialArapBtn?.addEventListener('click', async (e) => {
    e.stopPropagation();
    const webSerial = getWebSerial?.();
    if (!webSerial) return;
    setSerialError(serialArapError, '');
    const st = webSerial.getStatus();
    if (st.arapPortOpen) {
      try {
        await webSerial.closeArap('Disconnected by user');
      } catch (err) {
        setSerialError(serialArapError, String(err?.message || err));
      }
      render();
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
    render();
  });

  serialTashTalkBtn?.addEventListener('click', async (e) => {
    e.stopPropagation();
    const webSerial = getWebSerial?.();
    if (!webSerial) return;
    setSerialError(serialTashTalkError, '');
    const st = webSerial.getStatus();
    if (st.tashtalkPortOpen) {
      try {
        await webSerial.closeTashTalk('Disconnected by user');
      } catch (err) {
        setSerialError(serialTashTalkError, String(err?.message || err));
      }
      render();
      return;
    }
    try {
      await webSerial.openTashTalk({ baudRate: 1_000_000, hardwareFlowControl: true });
    } catch (err) {
      if (!isUserCancelledSerialError(err)) {
        setSerialError(serialTashTalkError, String(err?.message || err));
      }
    }
    render();
  });

  return {
    open,
    close,
    isOpen: () => isOpen,
    render,
    updateIndicator,
  };
}
