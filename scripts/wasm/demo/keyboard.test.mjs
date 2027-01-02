import test from 'node:test';
import assert from 'node:assert/strict';

import { createKeyboardForwarder } from '../gui/keyboard.js';

const KEY_A = 546;
const KEY_V = 567;
const META = 530;

function createKeyboard(clipboard, isMac = false) {
  const log = [];
  const exports = {
    wasi_gui_key: (key, down) => log.push(`${{ [KEY_A]: 'A', [KEY_V]: 'V', [META]: 'Cmd' }[key] ?? key}${down ? '+' : '-'}`),
    wasi_gui_mod: () => {},
    wasi_gui_text: () => log.push('text'),
    wasi_gui_set_clipboard_cache: () => log.push('clipboard'),
  };
  const keyboard = createKeyboardForwarder(exports, (_bytes, fn) => fn(0, 0), clipboard, isMac);
  const event = (code, options = {}) => ({
    code, key: 'x', ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, repeat: false,
    preventDefault() {}, ...options,
  });
  return {
    log,
    down: (code, options) => keyboard.keydown(event(code, options)),
    up: (code, options) => keyboard.keyup(event(code, options)),
  };
}

test('pressing a Command key again works, though a Mac browser never lets it go', () => {
  const { log, down, up } = createKeyboard(null);
  down('MetaLeft', { metaKey: true });
  down('KeyA', { metaKey: true });
  down('KeyA', { metaKey: true });
  up('MetaLeft');
  down('KeyA');
  up('KeyA');
  assert.deepEqual(log, ['Cmd+', 'A+', 'A-', 'A+', 'A-', 'Cmd-', 'A+', 'text', 'A-']);
});

test('a key that is pressed twice without being let go is pressed twice', () => {
  const { log, down } = createKeyboard(null);
  down('KeyA', { ctrlKey: true });
  down('KeyA', { ctrlKey: true, repeat: true });
  down('KeyA', { ctrlKey: true });
  assert.deepEqual(log, ['A+', 'A+', 'A-', 'A+']);
});

test('keys stay in order while the clipboard is read', async () => {
  const reads = [];
  const { log, down, up } = createKeyboard({ readText: () => new Promise((resolve) => reads.push(resolve)) });
  down('KeyV', { ctrlKey: true });
  up('KeyV', { ctrlKey: true });
  down('KeyV', { ctrlKey: true });
  up('KeyV');
  down('KeyA');
  assert.deepEqual(log, []);
  reads[0]('one');
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(log, ['clipboard', 'V+', 'V-']);
  reads[1]('two');
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(log, ['clipboard', 'V+', 'V-', 'clipboard', 'V+', 'V-', 'A+', 'text']);
});

test('characters that need AltGr or Option are typed, shortcuts are not', () => {
  const altGraph = { ctrlKey: true, altKey: true, getModifierState: (name) => name === 'AltGraph' };
  const typed = (options, isMac) => {
    const { log, down } = createKeyboard(null, isMac);
    down('KeyQ', options);
    return log.includes('text');
  };
  assert.ok(typed({ key: '@', ...altGraph }));
  assert.ok(typed({ key: '@', altKey: true }, true));
  assert.ok(!typed({ key: 'q', ctrlKey: true, altKey: true }));
  assert.ok(!typed({ key: 'q', ctrlKey: true }));
  assert.ok(!typed({ key: 'q', altKey: true }));
  assert.ok(!typed({ key: 'q', metaKey: true }, true));
});

test('the browser keeps its own shortcuts and gets nothing else', () => {
  const isTaken = (code, key, options = {}, isMac = false) => {
    const { down } = createKeyboard(null, isMac);
    let taken = false;
    down(code, { key, preventDefault() { taken = true; }, ...options });
    return taken;
  };
  // Firefox would open its search bar for these two.
  assert.ok(isTaken('Slash', '/'));
  assert.ok(isTaken('Quote', "'"));
  assert.ok(isTaken('Tab', 'Tab'));
  assert.ok(isTaken('KeyD', 'd', { ctrlKey: true }));
  assert.ok(isTaken('KeyD', 'd', { metaKey: true }, true));
  assert.ok(isTaken('KeyO', 'O', { ctrlKey: true, shiftKey: true }));
  assert.ok(!isTaken('KeyR', 'r', { ctrlKey: true }));
  assert.ok(!isTaken('KeyC', 'c', { ctrlKey: true }));
  assert.ok(!isTaken('KeyI', 'I', { ctrlKey: true, shiftKey: true }), 'the developer tools');
  assert.ok(!isTaken('KeyD', 'd', { ctrlKey: true }, true));
  assert.ok(!isTaken('F5', 'F5'));
});
