// ui/desktop-icons.mjs
// Right-aligned Classic Mac desktop icons (static app/machine icons, dynamic
// mounted YoreFS/AFP volume icons, and Platinum right-click volume context menu).

export function createDesktopIconsController({
  stageEl,
  iconsEl,
  contextMenuEl,
  manifest,
  getCurrentTheme,
  closeAllPopups,
  hasMachine,
  onOpenAfterTalk,
  onSelectTerminal,
  onOpenTerminal,
  onSelectMachine,
  onOpenMachine,
  onOpenMountedVolume,
  onOpenMountInTerminal,
  onEjectMount,
}) {
  const iconButtons = new Map();
  const mountedVolumeIcons = new Map(); // mountPath -> { btn: HTMLButtonElement, mount: object }
  let isContextMenuOpen = false;

  function closeContextMenu() {
    if (!isContextMenuOpen) return;
    isContextMenuOpen = false;
    contextMenuEl?.classList.add('hidden');
    if (contextMenuEl) {
      contextMenuEl.innerHTML = '';
      delete contextMenuEl.dataset.mountPath;
    }
  }

  function openVolumeContextMenu(mountRecord, clientX, clientY) {
    if (!contextMenuEl || !mountRecord) return;
    closeAllPopups?.();
    contextMenuEl.innerHTML = '';
    contextMenuEl.dataset.mountPath = mountRecord.path;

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
        closeContextMenu();
        void onClick();
      });
      contextMenuEl.appendChild(row);
    };

    addAction({
      id: 'open',
      label: 'Open',
      bold: true,
      onClick: () => onOpenMountedVolume?.(mountRecord),
    });
    addAction({
      id: 'open-terminal',
      label: 'Open in Terminal',
      onClick: () => onOpenMountInTerminal?.(mountRecord),
    });
    const sep = document.createElement('div');
    sep.className = 'tray-menu-sep';
    sep.setAttribute('role', 'separator');
    contextMenuEl.appendChild(sep);
    addAction({
      id: 'eject',
      label: 'Eject',
      onClick: () => onEjectMount?.(mountRecord),
    });

    contextMenuEl.classList.remove('hidden');
    const menuRect = contextMenuEl.getBoundingClientRect();
    const maxLeft = Math.max(6, window.innerWidth - menuRect.width - 6);
    const maxTop = Math.max(6, window.innerHeight - 40 - menuRect.height);
    const left = Math.max(6, Math.min(maxLeft, Math.round(clientX)));
    const top = Math.max(6, Math.min(maxTop, Math.round(clientY)));
    contextMenuEl.style.left = `${left}px`;
    contextMenuEl.style.top = `${top}px`;
    isContextMenuOpen = true;
  }

  function addDesktopIcon({ id, label, subtitle, iconUrl, darkIconUrl, pixelated, onSelect, onOpen }) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'desktop-icon';
    btn.dataset.iconId = id;
    btn.title = subtitle || label;

    const art = document.createElement('span');
    art.className = 'desktop-icon-art';
    const img = document.createElement('img');
    img.src = (getCurrentTheme() === 'dark' && darkIconUrl) ? darkIconUrl : iconUrl;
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
      closeAllPopups?.();
      for (const el of iconsEl.querySelectorAll('.desktop-icon')) {
        el.classList.toggle('selected', el === btn);
      }
      onSelect?.();
    });
    btn.addEventListener('dblclick', (e) => {
      e.stopPropagation();
      closeAllPopups?.();
      onOpen();
    });
    btn.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        closeAllPopups?.();
        onOpen();
      }
    });
    iconsEl.appendChild(btn);
    iconButtons.set(id, btn);
  }

  function updateIconStates() {
    for (const spec of manifest.machines) {
      const btn = iconButtons.get(spec.id);
      if (btn) btn.classList.toggle('running', Boolean(hasMachine?.(spec.id)));
    }
  }

  function syncMountedVolumeIcons(mounts) {
    const activePaths = new Set((mounts || []).map((m) => m.path));

    // Remove icons for unmounted volumes
    for (const [mountPath, rec] of Array.from(mountedVolumeIcons.entries())) {
      if (!activePaths.has(mountPath)) {
        rec.btn.remove();
        mountedVolumeIcons.delete(mountPath);
        iconButtons.delete(`mount:${mountPath}`);
        if (isContextMenuOpen && contextMenuEl?.dataset.mountPath === mountPath) {
          closeContextMenu();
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
          onOpenMountedVolume?.(holder.mount);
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
  }

  stageEl?.addEventListener('click', (e) => {
    if (e.target === stageEl) {
      for (const el of iconsEl.querySelectorAll('.desktop-icon')) {
        el.classList.remove('selected');
      }
    }
  });

  // Populate static desktop icons (AfterTalk, Terminal, and Classic Mac emulators)
  addDesktopIcon({
    id: 'aftertalk',
    label: 'AfterTalk',
    subtitle: 'Double-click to open or focus AfterTalk Chooser',
    iconUrl: './assets/Icons/app-icon.png',
    darkIconUrl: './assets/Icons/app-icon-dark.png',
    pixelated: false,
    onOpen: () => onOpenAfterTalk?.(),
  });

  addDesktopIcon({
    id: 'terminal',
    label: 'Terminal',
    subtitle: "Double-click to open Ghostty Terminal with live 'aft' CLI & YoreFS mounts",
    iconUrl: './terminal-32.png',
    pixelated: true,
    onSelect: () => onSelectTerminal?.(),
    onOpen: () => onOpenTerminal?.(),
  });

  for (const spec of manifest.machines) {
    addDesktopIcon({
      id: spec.id,
      label: spec.name,
      subtitle: `Double-click to boot ${spec.name} (${spec.subtitle}) on virtual AppleTalk LAN`,
      iconUrl: spec.icon,
      pixelated: spec.pixelatedIcon !== false,
      onSelect: () => onSelectMachine?.(spec.id),
      onOpen: () => onOpenMachine?.(spec.id),
    });
  }

  return {
    updateIconStates,
    syncMountedVolumeIcons,
    openVolumeContextMenu,
    closeContextMenu,
    isContextMenuOpen: () => isContextMenuOpen,
  };
}
