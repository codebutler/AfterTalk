// guest-keys.mjs
//
// Passes the browser's key events on to an emulated Mac. Shared by all emulators.

import { toMacKeyCode } from './basilisk-keymap.mjs';

/** The Mac's virtual key codes of Command, Shift, Caps Lock, Option and Control. */
const MAC_COMMAND = 0x37;
const MAC_MODIFIERS = new Set([MAC_COMMAND, 0x38, 0x39, 0x3a, 0x3b, 0x3e]);

/** Page controls that use keys themselves. */
const KEY_CONTROLS = 'input, textarea, select, button, a[href], summary, [contenteditable]:not([contenteditable="false"])';

/**
 * Whether the keys belong to a control of the page, such as the address field of the network panel or
 * a button. The Mac's window stays the active one while such a control is used.
 *
 * @param {Element} canvas - The Mac's screen
 * @param {Element|null} [focused]
 */
export function isPageControlFocused(canvas, focused = document.activeElement) {
  if (!focused?.closest?.(KEY_CONTROLS)) return false;
  // The buttons in the title bar of the Mac's own window leave the keys to the Mac.
  return !canvas.closest?.('.mac-window')?.contains(focused);
}

/**
 * Keeps track of the keys that the Mac believes are down, because their key-up can be lost: it goes
 * to another window, or the browser never sends it. Browsers on a Mac send none for a letter that is
 * let go while Command is down, and the emulated Mac would repeat that letter for ever. So a key
 * pressed with Command is let go at once, and Command's own key-up lets go of every other key.
 *
 * @param {(event: { type: 'keydown' | 'keyup', mkc: number }) => void} send
 */
export function createGuestKeys(send) {
  const held = new Set();

  function release(codes) {
    for (const mkc of codes) {
      if (held.delete(mkc)) send({ type: 'keyup', mkc });
    }
  }

  return {
    /** Returns whether the Mac has this key, so that the page leaves it alone. */
    keydown(e) {
      const mkc = toMacKeyCode(e.code);
      if (mkc === null) return false;
      const isShortcut = e.metaKey && !MAC_MODIFIERS.has(mkc);
      if (isShortcut && e.repeat) return true;
      held.add(mkc);
      send({ type: 'keydown', mkc });
      if (isShortcut) release([mkc]);
      return true;
    },

    /** Returns whether the Mac had this key down. */
    keyup(e) {
      const mkc = toMacKeyCode(e.code);
      if (mkc === null || !held.has(mkc)) return false;
      if (mkc === MAC_COMMAND) release([...held].filter((code) => !MAC_MODIFIERS.has(code)));
      release([mkc]);
      return true;
    },

    releaseAll() {
      release([...held]);
    },
  };
}
