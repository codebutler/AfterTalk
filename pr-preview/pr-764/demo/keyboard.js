// keyboard.js
//
// Passes the browser's keyboard events on to the desktop app. Shared by its own page and the web
// demo.

/** `KeyboardEvent.code` -> `ImGuiKey` (`imgui.h`, `enum ImGuiKey`). */
const KEY_MAP = {
  Tab: 512,
  ArrowLeft: 513,
  ArrowRight: 514,
  ArrowUp: 515,
  ArrowDown: 516,
  PageUp: 517,
  PageDown: 518,
  Home: 519,
  End: 520,
  Insert: 521,
  Delete: 522,
  Backspace: 523,
  Space: 524,
  Enter: 525,
  Escape: 526,
  ControlLeft: 527,
  ShiftLeft: 528,
  AltLeft: 529,
  MetaLeft: 530,
  ControlRight: 531,
  ShiftRight: 532,
  AltRight: 533,
  MetaRight: 534,
  ContextMenu: 535,
  Digit0: 536, Digit1: 537, Digit2: 538, Digit3: 539, Digit4: 540,
  Digit5: 541, Digit6: 542, Digit7: 543, Digit8: 544, Digit9: 545,
  KeyA: 546, KeyB: 547, KeyC: 548, KeyD: 549, KeyE: 550, KeyF: 551, KeyG: 552,
  KeyH: 553, KeyI: 554, KeyJ: 555, KeyK: 556, KeyL: 557, KeyM: 558, KeyN: 559,
  KeyO: 560, KeyP: 561, KeyQ: 562, KeyR: 563, KeyS: 564, KeyT: 565, KeyU: 566,
  KeyV: 567, KeyW: 568, KeyX: 569, KeyY: 570, KeyZ: 571,
  F1: 572, F2: 573, F3: 574, F4: 575, F5: 576, F6: 577,
  F7: 578, F8: 579, F9: 580, F10: 581, F11: 582, F12: 583,
  Quote: 596,
  Comma: 597,
  Minus: 598,
  Period: 599,
  Slash: 600,
  Semicolon: 601,
  Equal: 602,
  BracketLeft: 603,
  Backslash: 604,
  BracketRight: 605,
  Backquote: 606,
  NumpadEnter: 627,
};

const MODIFIER = /^(Control|Shift|Alt|Meta)(Left|Right)$/;

/** Keys that would scroll the page or move the focus. */
const KEPT_FROM_PAGE = new Set([
  'Tab', 'Backspace', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Space',
]);

/**
 * Letters that do something in the app together with Command, or Ctrl elsewhere, and something else in a browser,
 * such as a bookmark for D. Reloading the page and copying stay with the browser, and so do W, N and Q, which it
 * gives to no page.
 */
const APP_SHORTCUTS = new Set([
  'KeyA', 'KeyB', 'KeyD', 'KeyE', 'KeyI', 'KeyK', 'KeyO', 'KeyU', 'Comma',
]);

/** The same together with Shift: Observe and a screenshot of a Mac that is controlled. */
const APP_SHIFT_SHORTCUTS = new Set(['KeyO', 'KeyS']);

function isAppShortcut({ code, ctrlKey, shiftKey, altKey, metaKey }, isMac) {
  if (altKey || !(isMac ? metaKey : ctrlKey)) return false;
  return (shiftKey ? APP_SHIFT_SHORTCUTS : APP_SHORTCUTS).has(code);
}

/** Option on a Mac types characters, such as "@" on a German keyboard. Alt elsewhere does not. */
const IS_MAC = /Mac|iPhone|iPad/.test(globalThis.navigator?.platform ?? '');

/**
 * The character that a key press types, or `null` for a shortcut. AltGr types characters too, and
 * Windows reports it as Ctrl and Alt together.
 */
function typedText(e, isMac) {
  const { key, ctrlKey, altKey, metaKey } = e;
  if (metaKey || !key || [...key].length !== 1) return null;
  if (!ctrlKey && !altKey) return key;
  const typesCharacter = isMac
    ? altKey && !ctrlKey
    : e.getModifierState?.('AltGraph') || (ctrlKey && altKey && !/[a-z0-9]/i.test(key));
  return typesCharacter ? key : null;
}

/** After this time a paste goes ahead with the clipboard as it was, so that typing never stops. */
const CLIPBOARD_WAIT_MS = 10_000;

/**
 * Turns browser key events into the app's.
 *
 * Browsers on a Mac send no `keyup` for a letter that is let go while Command is down. The app
 * would think that the letter is still held, and ignore the next press. So a key pressed with
 * Command is let go at once, and one that is pressed again was let go before.
 *
 * Reading the clipboard takes time, and longer when the browser asks the user for permission.
 * Events that arrive meanwhile wait for it, so that all stay in order.
 *
 * @param {object} exports of `AfterTalkGUI.wasm`
 * @param {(bytes: Uint8Array, fn: (ptr: number, len: number) => void) => void} withWasmBytes
 * @param {Clipboard} [clipboard]
 * @param {boolean} [isMac] whether the browser runs on a Mac
 */
export function createKeyboardForwarder(
  exports, withWasmBytes, clipboard = globalThis.navigator?.clipboard, isMac = IS_MAC,
) {
  const encoder = new TextEncoder();
  const held = new Set();
  /** Events that wait for the clipboard, or `null` when nothing waits. */
  let waiting = null;

  function inOrder(action) {
    if (waiting) waiting.push(action);
    else action();
  }

  function setKey(key, isDown) {
    if (isDown) held.add(key);
    else held.delete(key);
    exports.wasi_gui_key(key, isDown ? 1 : 0);
  }

  function setModifiers(e) {
    exports.wasi_gui_mod(e.ctrlKey ? 1 : 0, e.shiftKey ? 1 : 0, e.altKey ? 1 : 0, e.metaKey ? 1 : 0);
  }

  async function readClipboard() {
    waiting = [];
    let timer;
    try {
      const text = await Promise.race([
        clipboard.readText(),
        new Promise((resolve) => { timer = setTimeout(resolve, CLIPBOARD_WAIT_MS, null); }),
      ]);
      if (text !== null) {
        withWasmBytes(encoder.encode(text), (ptr, len) => exports.wasi_gui_set_clipboard_cache(ptr, len));
      }
    } catch {
      // Not allowed: the app pastes what it copied itself.
    } finally {
      clearTimeout(timer);
      const actions = waiting;
      waiting = null;
      // One of them may be another paste, after which the rest waits again.
      for (const action of actions) inOrder(action);
    }
  }

  return {
    keydown(e) {
      const { code, ctrlKey, shiftKey, altKey, metaKey, repeat } = e;
      const text = typedText(e, isMac);
      // Firefox searches the page when "/" or "'" is typed outside a text field.
      if (text !== null || KEPT_FROM_PAGE.has(code) || isAppShortcut(e, isMac)) e.preventDefault();
      inOrder(() => {
        const press = () => {
          setModifiers({ ctrlKey, shiftKey, altKey, metaKey });
          const key = KEY_MAP[code];
          if (key) {
            if (held.has(key) && !repeat) setKey(key, false);
            setKey(key, true);
            if (metaKey && !MODIFIER.test(code)) setKey(key, false);
          }
          if (text !== null) {
            withWasmBytes(encoder.encode(text), (ptr, len) => exports.wasi_gui_text(ptr, len));
          }
        };
        if ((metaKey || ctrlKey) && code === 'KeyV' && clipboard?.readText) {
          void readClipboard();
          waiting.push(press);
        } else {
          press();
        }
      });
    },

    keyup(e) {
      const { code, ctrlKey, shiftKey, altKey, metaKey } = e;
      inOrder(() => {
        setModifiers({ ctrlKey, shiftKey, altKey, metaKey });
        const key = KEY_MAP[code];
        if (key && held.has(key)) setKey(key, false);
      });
    },
  };
}
