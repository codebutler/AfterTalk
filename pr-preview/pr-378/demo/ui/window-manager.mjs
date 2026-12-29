// ui/window-manager.mjs
// Floating Platinum window z-order, drag handling, and bottom taskbar button rendering.

export class DesktopWindowManager {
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

export function renderTaskbarWindows({
  taskbarWindowsEl,
  wm,
  currentTheme,
  machines,
  terminalState,
  aftertalkHost,
  onClosePopups,
}) {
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
      onClosePopups?.();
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
