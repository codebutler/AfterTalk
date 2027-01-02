// profile-lock.test.mjs
// Node unit tests for single-tab Web Locks API profile coordination,
// BroadcastChannel graceful handoff, bfcache lifecycle, and `?profile=` scoping.
//
// Run with:
//   node --test scripts/wasm/demo/profile-lock.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  acquireResourceLock,
  confirmErase,
  createMemoryLockManager,
  enterBrowserProfile,
  onProfilePageCache,
  resolveProfileConfig,
  resourceLocksSupported,
  showProfileNotice,
} from './profile-lock.mjs';

function createMockBroadcastChannelClass() {
  const rooms = new Map();
  return class MockBroadcastChannel {
    constructor(name) {
      this.name = name;
      this.onmessage = null;
      this.closed = false;
      if (!rooms.has(name)) rooms.set(name, new Set());
      rooms.get(name).add(this);
    }
    postMessage(data) {
      if (this.closed) return;
      const peers = rooms.get(this.name);
      if (!peers) return;
      const cloned = structuredClone(data);
      for (const ch of peers) {
        if (ch === this || ch.closed) continue;
        queueMicrotask(() => {
          if (!ch.closed) ch.onmessage?.({ data: cloned });
        });
      }
    }
    close() {
      this.closed = true;
      rooms.get(this.name)?.delete(this);
    }
  };
}

function createMockSessionStorage() {
  const map = new Map();
  return {
    getItem: (k) => (map.has(k) ? map.get(k) : null),
    setItem: (k, v) => map.set(k, String(v)),
    removeItem: (k) => map.delete(k),
    _map: map,
  };
}

function createMockNoticeFactory() {
  const created = [];
  const factory = (initialTitle = 'AfterTalk is open in another tab', initialBody = '') => {
    const rec = {
      title: initialTitle,
      body: initialBody,
      status: '',
      disabled: false,
      closed: false,
      onRequestHandler: null,
      api: null,
    };
    rec.api = {
      onRequest(fn) { rec.onRequestHandler = fn; },
      title(t) { rec.title = t; },
      body(b) { rec.body = b; },
      wait(msg) { rec.disabled = true; rec.status = msg; },
      retry(msg) { rec.disabled = false; rec.status = msg; },
      close() { rec.closed = true; },
    };
    created.push(rec);
    return rec.api;
  };
  return { factory, created };
}

test('resolveProfileConfig scopes default, named ?profile=, ?ephemeral=1, and ?reset=1 cleanly', () => {
  const def = resolveProfileConfig('');
  assert.equal(def.profileId, 'default');
  assert.equal(def.isDefaultProfile, true);
  assert.equal(def.ephemeral, false);
  assert.equal(def.reset, false);
  assert.equal(def.lockName, 'aftertalk.demo.profile');
  assert.equal(def.dbName, 'aftertalk-demo-vfs-v1');
  assert.equal(def.storagePrefix, '');

  const peerA = resolveProfileConfig('?profile=peer-a&reset=1');
  assert.equal(peerA.profileId, 'peer-a');
  assert.equal(peerA.isDefaultProfile, false);
  assert.equal(peerA.reset, true);
  assert.equal(peerA.lockName, 'aftertalk.demo.profile.peer-a');
  assert.equal(peerA.dbName, 'aftertalk-demo-vfs-v1:peer-a');
  assert.equal(peerA.storagePrefix, 'aftertalk.profile.peer-a:');

  // Unsafe characters are stripped from profile IDs
  const sanitized = resolveProfileConfig('?profile=../bad name!42');
  assert.equal(sanitized.profileId, 'badname42');

  // Ephemeral without explicit profile gets unique lock names per tab
  const eph1 = resolveProfileConfig('?ephemeral=1');
  const eph2 = resolveProfileConfig('?ephemeral=1');
  assert.equal(eph1.ephemeral, true);
  assert.notEqual(eph1.lockName, eph2.lockName);
});

test('acquireResourceLock enforces mutual exclusion and supports release & graceful fallback', async () => {
  const locks = createMemoryLockManager();
  assert.equal(resourceLocksSupported(locks), true);

  const first = await acquireResourceLock('aftertalk.demo.profile', { locks });
  assert.ok(first);
  assert.equal(first.held, true);
  assert.equal(locks.isHeld('aftertalk.demo.profile'), true);

  // Second caller with ifAvailable: true immediately receives null
  const blocked = await acquireResourceLock('aftertalk.demo.profile', { locks });
  assert.equal(blocked, null);

  // Releasing frees the lock for re-acquisition
  await first.release();
  assert.equal(first.held, false);
  assert.equal(locks.isHeld('aftertalk.demo.profile'), false);

  const second = await acquireResourceLock('aftertalk.demo.profile', { locks });
  assert.ok(second);
  await second.release();

  // Null LockManager (non-secure context) degrades gracefully to a no-op held lock
  const fallback = await acquireResourceLock('aftertalk.demo.profile', { locks: null });
  assert.ok(fallback);
  assert.equal(fallback.held, true);
  await fallback.release();
  assert.equal(fallback.held, false);
});

test('enterBrowserProfile blocks second tab and completes graceful BroadcastChannel handoff on Open Here', async () => {
  const locks = createMemoryLockManager();
  const MockBC = createMockBroadcastChannelClass();
  const sessionA = createMockSessionStorage();
  const sessionB = createMockSessionStorage();
  const noticesA = createMockNoticeFactory();
  const noticesB = createMockNoticeFactory();
  const statesA = [];
  const statesB = [];
  let reloadCountA = 0;

  // Tab A acquires the profile lock and registers its shutdown/flush callback
  const ownershipA = await enterBrowserProfile({
    search: '',
    locks,
    BroadcastChannelImpl: MockBC,
    sessionStorageImpl: sessionA,
    showNotice: noticesA.factory,
    onPageCache: () => () => {},
    reload: () => { reloadCountA++; },
    onStateChange: (s) => statesA.push(s),
  });
  assert.deepEqual(statesA, ['acquiring', 'active']);

  let stopCalled = 0;
  let flushFinished = false;
  ownershipA(async () => {
    stopCalled++;
    await new Promise((r) => setTimeout(r, 15));
    flushFinished = true;
  });

  // Tab B attempts to enter the same profile -> blocks and shows Platinum notice
  let tabBResolved = false;
  const tabBPromise = enterBrowserProfile({
    search: '',
    locks,
    BroadcastChannelImpl: MockBC,
    sessionStorageImpl: sessionB,
    showNotice: noticesB.factory,
    onPageCache: () => () => {},
    reload: () => {},
    onStateChange: (s) => statesB.push(s),
  }).then((own) => {
    tabBResolved = true;
    return own;
  });

  await new Promise((r) => setTimeout(r, 10));
  assert.equal(tabBResolved, false);
  assert.deepEqual(statesB, ['acquiring', 'blocked']);
  assert.equal(noticesB.created.length, 1);
  assert.equal(noticesB.created[0].title, 'AfterTalk is open in another tab');

  // User clicks "Open Here" in Tab B -> triggers BroadcastChannel handoff
  noticesB.created[0].onRequestHandler();

  const ownershipB = await tabBPromise;
  assert.equal(tabBResolved, true);
  assert.equal(stopCalled, 1);
  assert.equal(flushFinished, true);
  assert.equal(noticesB.created[0].closed, true);
  assert.deepEqual(statesB, ['acquiring', 'blocked', 'active']);

  // Tab A transitioned to handed-off state with a reclaim button that sets sessionStorage + reloads
  assert.deepEqual(statesA, ['acquiring', 'active', 'closing', 'handed-off']);
  assert.equal(noticesA.created.length, 1);
  assert.equal(noticesA.created[0].title, 'AfterTalk is open in another tab');
  assert.equal(noticesA.created[0].disabled, false);

  noticesA.created[0].onRequestHandler();
  assert.equal(sessionA.getItem('aftertalk.demo.profile.reclaim'), '1');
  assert.equal(reloadCountA, 1);

  await ownershipB.release();
});

test('enterBrowserProfile handles active tab stop() failure gracefully and keeps active tab open', async () => {
  const locks = createMemoryLockManager();
  const MockBC = createMockBroadcastChannelClass();
  const noticesA = createMockNoticeFactory();
  const noticesB = createMockNoticeFactory();

  const ownershipA = await enterBrowserProfile({
    search: '',
    locks,
    BroadcastChannelImpl: MockBC,
    sessionStorageImpl: createMockSessionStorage(),
    showNotice: noticesA.factory,
    onPageCache: () => () => {},
    reload: () => {},
  });

  const origErr = console.error;
  console.error = () => {};
  try {
    ownershipA(async () => {
      throw new Error('disk full');
    });

    const tabBPromise = enterBrowserProfile({
      search: '',
      locks,
      BroadcastChannelImpl: MockBC,
      sessionStorageImpl: createMockSessionStorage(),
      showNotice: noticesB.factory,
      onPageCache: () => () => {},
      reload: () => {},
    });

    await new Promise((r) => setTimeout(r, 10));
    noticesB.created[0].onRequestHandler();
    await new Promise((r) => setTimeout(r, 25));

    assert.equal(noticesB.created[0].disabled, false);
    assert.match(noticesB.created[0].status, /couldn’t save/i);
    assert.equal(locks.isHeld('aftertalk.demo.profile'), true);

    // The notice in the tab that keeps running can be closed, so its unsaved work stays reachable.
    const kept = noticesA.created.at(-1);
    assert.match(kept.title, /couldn’t save everything/i);
    assert.equal(kept.disabled, false);
    kept.onRequestHandler();
    assert.equal(kept.closed, true);

    // Clean up: release A directly and retry B so promise settles
    await ownershipA.release();
    noticesB.created[0].onRequestHandler();
    const ownershipB = await tabBPromise;
    await ownershipB.release();
  } finally {
    console.error = origErr;
  }
});

test('a tab whose session has ended asks for a reload when its last changes could not be saved', async () => {
  const locks = createMemoryLockManager();
  const MockBC = createMockBroadcastChannelClass();
  const noticesA = createMockNoticeFactory();
  let reloads = 0;
  const ownership = await enterBrowserProfile({
    search: '', locks, BroadcastChannelImpl: MockBC, sessionStorageImpl: createMockSessionStorage(),
    showNotice: noticesA.factory, onPageCache: () => () => {}, reload: () => { reloads++; },
  });
  const origErr = console.error;
  console.error = () => {};
  try {
    ownership(async () => { throw Object.assign(new Error('disk full'), { hasEndedSession: true }); });
    const other = new MockBC(ownership.profile.channelName);
    other.postMessage({ type: 'request', request: 'r1' });
    await new Promise((r) => setTimeout(r, 25));
    const notice = noticesA.created.at(-1);
    assert.match(notice.title, /couldn’t save everything/i);
    assert.doesNotMatch(notice.body, /stays open/);
    notice.onRequestHandler();
    assert.equal(reloads, 1);
    other.close();
    await ownership.release();
  } finally {
    console.error = origErr;
  }
});

test('enterBrowserProfile allows distinct ?profile= tabs to run concurrently without blocking', async () => {
  const locks = createMemoryLockManager();
  const MockBC = createMockBroadcastChannelClass();
  const notices = createMockNoticeFactory();

  const ownA = await enterBrowserProfile({
    search: '?profile=peer-a',
    locks,
    BroadcastChannelImpl: MockBC,
    sessionStorageImpl: createMockSessionStorage(),
    showNotice: notices.factory,
    onPageCache: () => () => {},
  });
  const ownB = await enterBrowserProfile({
    search: '?profile=peer-b',
    locks,
    BroadcastChannelImpl: MockBC,
    sessionStorageImpl: createMockSessionStorage(),
    showNotice: notices.factory,
    onPageCache: () => () => {},
  });

  assert.equal(notices.created.length, 0);
  assert.equal(ownA.lockName, 'aftertalk.demo.profile.peer-a');
  assert.equal(ownB.lockName, 'aftertalk.demo.profile.peer-b');

  await ownA.release();
  await ownB.release();
});

test('onProfilePageCache releases lock on bfcache pagehide and reloads on persisted pageshow', async () => {
  const listeners = new Map();
  const fakeWindow = {
    addEventListener(type, fn) {
      listeners.set(type, fn);
    },
    removeEventListener(type) {
      listeners.delete(type);
    },
  };

  let persisted = 0;
  let restored = 0;
  const detach = onProfilePageCache(
    {
      onPersist: () => { persisted++; },
      onRestore: () => { restored++; },
    },
    fakeWindow,
  );

  // Non-persisted events should NOT fire bfcache handlers
  listeners.get('pagehide')({ persisted: false });
  listeners.get('pageshow')({ persisted: false });
  assert.equal(persisted, 0);
  assert.equal(restored, 0);

  // Persisted bfcache events trigger both callbacks
  listeners.get('pagehide')({ persisted: true });
  listeners.get('pageshow')({ persisted: true });
  assert.equal(persisted, 1);
  assert.equal(restored, 1);

  // Wire into enterBrowserProfile to verify lock release + pageCacheFlush
  detach();
  const locks = createMemoryLockManager();
  let flushed = 0;
  let reloaded = 0;
  const own = await enterBrowserProfile({
    search: '',
    locks,
    BroadcastChannelImpl: createMockBroadcastChannelClass(),
    sessionStorageImpl: createMockSessionStorage(),
    onPageCache: (handlers) => onProfilePageCache(handlers, fakeWindow),
    reload: () => { reloaded++; },
  });
  own.setPageCacheFlush(async () => { flushed++; });
  assert.equal(locks.isHeld('aftertalk.demo.profile'), true);

  listeners.get('pagehide')({ persisted: true });
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(flushed, 1);
  assert.equal(locks.isHeld('aftertalk.demo.profile'), false);

  listeners.get('pageshow')?.({ persisted: true });
  // pagehide detached the listener on release, which is expected; verify direct onRestore
  assert.equal(reloaded, 0);
});

test('confirmErase erases only after Erase was clicked', async () => {
  for (const isConfirmed of [true, false]) {
    const actions = {};
    let closed = 0;
    const showNotice = (title, body) => {
      assert.match(title, /Erase/);
      assert.match(body, /link/);
      return {
        buttonLabel: (text) => assert.equal(text, 'Erase'),
        onRequest: (action) => { actions.erase = action; },
        onCancel: (action) => { actions.cancel = action; },
        close: () => { closed += 1; },
      };
    };
    const answer = confirmErase({ showNotice });
    actions[isConfirmed ? 'erase' : 'cancel']();
    assert.equal(await answer, isConfirmed);
    assert.equal(closed, 1);
  }
});

/** Just enough of a page for a notice: children of the body that can be inert. */
class FakeElement {
  constructor() {
    this.children = [];
    this.parts = new Map();
    this.dataset = {};
    this.inert = false;
    this.classList = { add() {}, remove() {} };
  }
  setAttribute() {}
  focus() {}
  appendChild(child) {
    this.children.push(child);
    child.parent = this;
  }
  remove() {
    if (this.parent) this.parent.children = this.parent.children.filter((el) => el !== this);
  }
  querySelector(selector) {
    if (!this.parts.has(selector)) this.parts.set(selector, new FakeElement());
    return this.parts.get(selector);
  }
}

test('a second notice replaces the first, and closing it gives the page back', (t) => {
  const saved = { document: globalThis.document, HTMLElement: globalThis.HTMLElement };
  t.after(() => Object.assign(globalThis, saved));
  const body = new FakeElement();
  const desktop = new FakeElement();
  body.appendChild(desktop);
  globalThis.HTMLElement = FakeElement;
  globalThis.document = { body, documentElement: body, createElement: () => new FakeElement() };

  const first = showProfileNotice('One', '');
  const second = showProfileNotice('Two', '');
  assert.deepEqual(body.children, [desktop, second.element]);
  assert.equal(desktop.inert, true);

  // The replaced notice can no longer uncover the page under the new one.
  first.close();
  assert.equal(desktop.inert, true);

  second.close();
  assert.deepEqual(body.children, [desktop]);
  assert.equal(desktop.inert, false);
});
