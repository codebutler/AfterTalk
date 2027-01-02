// ui/tray-menu.mjs
// Authentic Mac OS 9 Platinum upward system tray popup menu driven directly
// by SwiftImGui `SystemTray` (`StatusBarController`).

export function createTrayMenuController({
  trayBtn,
  trayMenuEl,
  getAfterTalkHost,
  onBeforeOpen,
  onFocusAfterTalk,
}) {
  let isOpen = false;

  function close() {
    if (!isOpen) return;
    isOpen = false;
    trayMenuEl?.classList.add('hidden');
    trayBtn?.classList.remove('is-open');
    trayBtn?.setAttribute('aria-expanded', 'false');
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
          close();
          getAfterTalkHost()?.invokeTrayItem(item.id);
          const isHidingAfterTalk = item.title === 'Show AfterTalk' && item.isChecked === true;
          if (item.title !== 'Quit AfterTalk' && !isHidingAfterTalk) {
            onFocusAfterTalk?.();
          }
        });
      }
      container.appendChild(row);
      addedAny = true;
      lastWasSeparator = false;
    }
  }

  function open() {
    const aftertalkHost = getAfterTalkHost();
    if (!trayMenuEl || !aftertalkHost) return;
    onBeforeOpen?.();
    const snapshot = aftertalkHost.getTrayMenu();
    if (snapshot?.tooltip && trayBtn) {
      trayBtn.title = snapshot.tooltip;
    }
    trayMenuEl.innerHTML = '';
    renderTrayMenuList(trayMenuEl, snapshot?.items || []);
    trayMenuEl.classList.remove('hidden');
    trayBtn?.classList.add('is-open');
    trayBtn?.setAttribute('aria-expanded', 'true');
    isOpen = true;
  }

  trayBtn?.addEventListener('click', (e) => {
    e.stopPropagation();
    if (isOpen) close();
    else open();
  });

  return {
    open,
    close,
    isOpen: () => isOpen,
  };
}
