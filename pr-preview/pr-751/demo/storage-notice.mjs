/** The strip that says what the browser could not save. It stays until everything is saved or someone closes it. */

/** Names two things at most: `“Big.sit”, “Letter” and 3 more`. */
function nameFiles(paths) {
  const names = new Set(paths.map((path) => (
    path.endsWith('.plist') && !path.includes('/Shared/') ? 'your settings' : `\u201c${path.slice(path.lastIndexOf('/') + 1)}\u201d`
  )));
  const shown = Array.from(names).slice(0, 2);
  const more = names.size - shown.length;
  return more > 0 ? `${shown.join(', ')} and ${more} more` : shown.join(' and ');
}

export class StorageNotice {
  /** @param {HTMLElement} element */
  constructor(element) {
    this._element = element;
    this._closedFor = new Set();
  }

  /** @param {string[]} paths The files that are not saved, or an empty list when all are. */
  showUnsaved(paths) {
    if (paths.length === 0) {
      this._closedFor.clear();
      this._hide();
      return;
    }
    // Saving is tried again every few seconds, so a closed notice comes back only for another file.
    if (paths.every((path) => this._closedFor.has(path))) return;
    this._show(
      'Some changes are not saved',
      `This browser has no room for ${nameFiles(paths)}. Delete files you don\u2019t need, or what is not saved `
        + 'is lost when you close this page.',
      () => { this._closedFor = new Set(paths); },
    );
  }

  showTemporary() {
    this._show(
      'Nothing will be saved',
      'This browser does not let the demo store anything. Your files and settings are lost when you close this page.',
    );
  }

  _show(title, text, onClose) {
    const doc = this._element.ownerDocument;
    const make = (tag, className, textContent = '') => {
      const el = doc.createElement(tag);
      el.className = className;
      el.textContent = textContent;
      return el;
    };
    const icon = make('img', 'print-banner-icon');
    icon.src = './assets/Icons/caution_32.png';
    icon.alt = '';
    const copy = make('div', 'print-banner-copy');
    copy.append(make('div', 'print-banner-title', title), make('div', 'print-banner-sub', text));
    const close = make('button', 'plat-btn print-banner-close', '\u00d7');
    close.type = 'button';
    close.title = 'Close';
    close.addEventListener('click', () => {
      onClose?.();
      this._hide();
    });
    this._element.replaceChildren(icon, copy, close);
    this._element.classList.remove('hidden');
  }

  _hide() {
    this._element.classList.add('hidden');
    this._element.replaceChildren();
  }
}
