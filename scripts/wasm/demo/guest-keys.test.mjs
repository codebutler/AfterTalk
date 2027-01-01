import test from 'node:test';
import assert from 'node:assert/strict';

import { createGuestKeys, isPageControlFocused } from './guest-keys.mjs';

test('no key stays pressed in the Mac', () => {
  const held = new Set();
  const keys = createGuestKeys(({ type, mkc }) => (type === 'keydown' ? held.add(mkc) : held.delete(mkc)));
  keys.keydown({ code: 'MetaLeft' });
  // A Mac browser does not report that C is let go while Command is held.
  keys.keydown({ code: 'KeyC', metaKey: true });
  assert.equal(held.size, 1);
  keys.keyup({ code: 'MetaLeft' });
  assert.equal(held.size, 0);

  keys.keydown({ code: 'ControlRight' });
  keys.keydown({ code: 'KeyA' });
  keys.releaseAll();
  assert.equal(held.size, 0);
});

test('keys typed in a field of the page do not go to the Mac', () => {
  const titleBarButton = { closest: () => titleBarButton };
  const canvas = { closest: () => ({ contains: (element) => element === titleBarButton }) };
  const field = { closest: () => field };
  assert.equal(isPageControlFocused(canvas, field), true);
  assert.equal(isPageControlFocused(canvas, titleBarButton), false);
  assert.equal(isPageControlFocused(canvas, { closest: () => null }), false);
  assert.equal(isPageControlFocused(canvas, null), false);
});
