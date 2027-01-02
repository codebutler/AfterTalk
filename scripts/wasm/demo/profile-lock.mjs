// profile-lock.mjs
// Single-tab exclusive profile lock using the Web Locks API (`navigator.locks`)
// with graceful BroadcastChannel handoff and bfcache handling (ported from
// Yore's proven `browser-profile.ts` + `locks.ts` architecture).
//
// Guarantees:
// 1. Only one tab per profile (`?profile=<id>`, default `'default'`) can boot
//    AfterTalk WASM and Classic Mac emulators at a time, preventing IndexedDB
//    last-write-wins corruption of P2P identity, TrustStore, settings, and VFS.
// 2. Closing or crashing a tab automatically releases its Web Lock with zero
//    stale-lock risk.
// 3. Opening a second tab for the same profile renders a Classic Mac OS 9
//    Platinum modal ("AfterTalk is open in another tab") with an "Open Here"
//    button that performs a clean BroadcastChannel handoff (active tab flushes
//    IndexedDB + stops P2P/emulators + releases lock -> new tab acquires lock
//    and boots).
// 4. Multi-tab P2P testing remains first-class via distinct `?profile=<name>`
//    or `?ephemeral=1` query parameters.

const DEFAULT_LOCK_NAME = 'aftertalk.demo.profile';
const DEFAULT_DB_NAME = 'aftertalk-demo-vfs-v1';
const DEFAULT_RECLAIM_KEY = 'aftertalk.demo.profile.reclaim';

/**
 * Parses URL query parameters to determine the active browser profile namespace,
 * Web Lock name, BroadcastChannel name, IndexedDB name, and flags.
 *
 * - Default `/demo/`: single-tab lock `'aftertalk.demo.profile'`, persistent IDB
 * - `?profile=peer-a`: isolated lock `'aftertalk.demo.profile.peer-a'`, isolated IDB & storage
 * - `?ephemeral=1`: in-memory storage only (touches neither IDB nor localStorage)
 * - `?reset=1`: asks whether to erase the saved data of the resolved profile before booting
 *
 * @param {string} [search]
 */
export function resolveProfileConfig(search = '') {
  const params = new URLSearchParams(search || '');
  const rawProfile = (params.get('profile') || '').trim();
  const sanitized = rawProfile.replace(/[^a-zA-Z0-9_-]/g, '').slice(0, 48);
  const hasExplicitProfile = sanitized.length > 0;
  const ephemeral = /^(1|true|yes)$/i.test(params.get('ephemeral') || '');
  const reset = /^(1|true|yes)$/i.test(params.get('reset') || '');

  const profileId = hasExplicitProfile ? sanitized : 'default';
  const isDefaultProfile = !hasExplicitProfile;

  // When `?ephemeral=1` is passed without an explicit `?profile=...`, give this
  // tab a unique non-blocking ephemeral lock so clean CI tabs never collide.
  let lockName;
  if (ephemeral && isDefaultProfile) {
    const rand = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID()
      : `${Date.now()}-${Math.random().toString(16).slice(2)}`;
    lockName = `${DEFAULT_LOCK_NAME}.ephemeral.${rand}`;
  } else {
    lockName = isDefaultProfile ? DEFAULT_LOCK_NAME : `${DEFAULT_LOCK_NAME}.${profileId}`;
  }

  return {
    profileId,
    isDefaultProfile,
    hasExplicitProfile,
    ephemeral,
    reset,
    lockName,
    channelName: lockName,
    reclaimKey: isDefaultProfile ? DEFAULT_RECLAIM_KEY : `${DEFAULT_RECLAIM_KEY}.${profileId}`,
    storagePrefix: isDefaultProfile ? '' : `aftertalk.profile.${profileId}:`,
    dbName: isDefaultProfile ? DEFAULT_DB_NAME : `${DEFAULT_DB_NAME}:${profileId}`,
  };
}

function defaultLockManager() {
  return globalThis.navigator?.locks ?? null;
}

/**
 * True when a real (or injected) Web Locks API LockManager is available.
 * @param {object} [locks]
 */
export function resourceLocksSupported(locks) {
  return Boolean(locks ?? defaultLockManager());
}

/**
 * Claims exclusive ownership of `name` across tabs of this origin using
 * `navigator.locks.request(name, { mode: 'exclusive', ifAvailable }, ...)`.
 *
 * Returns a held lock handle `{ name, held, release(), whenReleased }`, or `null`
 * immediately when `ifAvailable` is true (default) and another tab holds the lock.
 *
 * When `navigator.locks` is unavailable (rare non-secure context), degrades
 * gracefully to a no-op held lock so offline/test environments never crash.
 *
 * @param {string} name
 * @param {{ ifAvailable?: boolean, locks?: object }} [opts]
 */
export async function acquireResourceLock(name, opts = {}) {
  if (!name) throw new Error('acquireResourceLock: name is required');
  const ifAvailable = opts.ifAvailable !== false;
  const locks = opts.locks !== undefined ? opts.locks : defaultLockManager();

  if (!locks) {
    let held = true;
    let releaseGate = null;
    const whenReleased = new Promise((resolve) => {
      releaseGate = resolve;
    });
    return {
      name,
      get held() {
        return held;
      },
      whenReleased,
      async release() {
        if (!held) return whenReleased;
        held = false;
        releaseGate?.();
        return whenReleased;
      },
    };
  }

  return new Promise((resolve, reject) => {
    let settled = false;
    let held = false;
    let releaseGate = null;
    const stayHeld = new Promise((r) => {
      releaseGate = r;
    });

    let whenReleasedResolve;
    const whenReleased = new Promise((r) => {
      whenReleasedResolve = r;
    });

    const lockHandle = {
      name,
      get held() {
        return held;
      },
      whenReleased,
      async release() {
        if (held) {
          held = false;
          releaseGate?.();
        }
        return whenReleased;
      },
    };

    // The browser holds the lock for the exact lifetime of the Promise returned
    // by `callback`. Closing or crashing the tab drops the lock automatically.
    const requestDone = locks.request(name, { mode: 'exclusive', ifAvailable }, async (lock) => {
      if (!lock) {
        if (!settled) {
          settled = true;
          resolve(null);
        }
        return;
      }
      held = true;
      if (!settled) {
        settled = true;
        resolve(lockHandle);
      }
      await stayHeld;
    });

    Promise.resolve(requestDone).then(
      () => {
        whenReleasedResolve();
      },
      (err) => {
        whenReleasedResolve();
        if (!settled) {
          settled = true;
          reject(err instanceof Error ? err : new Error(String(err)));
        }
      },
    );
  });
}

/**
 * Deterministic in-memory LockManager mirroring Web Locks exclusive +
 * `ifAvailable` semantics for Node unit tests.
 */
export function createMemoryLockManager() {
  const held = new Set();
  const waiters = new Map();

  function enqueue(name, waiter) {
    const q = waiters.get(name) || [];
    q.push(waiter);
    waiters.set(name, q);
  }

  function wakeNext(name) {
    const q = waiters.get(name);
    if (!q || q.length === 0) {
      waiters.delete(name);
      return;
    }
    const next = q.shift();
    if (!q.length) waiters.delete(name);
    next?.proceed(true);
  }

  return {
    request(name, options, callback) {
      const ifAvailable = Boolean(options?.ifAvailable);

      const run = async (got) => {
        if (!got) return callback(null);
        held.add(name);
        try {
          return await callback({ name });
        } finally {
          held.delete(name);
          wakeNext(name);
        }
      };

      if (!held.has(name)) return run(true);
      if (ifAvailable) return Promise.resolve(callback(null));
      return new Promise((resolve, reject) => {
        enqueue(name, {
          proceed: (ok) => {
            run(ok).then(resolve, reject);
          },
        });
      });
    },
    isHeld(name) {
      return held.has(name);
    },
  };
}

/**
 * Releases profile ownership when a browser freezes the page into BFCache
 * (`pagehide` with `event.persisted`), and reloads if restored (`pageshow`
 * with `event.persisted`) so the tab cleanly re-acquires the Web Lock.
 *
 * @param {{ onPersist?: () => void, onRestore?: () => void }} handlers
 * @param {Window|EventTarget} [targetWindow]
 */
export function onProfilePageCache(handlers, targetWindow = globalThis.window) {
  if (!targetWindow || typeof targetWindow.addEventListener !== 'function') {
    return () => {};
  }
  const handlePageHide = (event) => {
    if (event?.persisted) handlers.onPersist?.();
  };
  const handlePageShow = (event) => {
    if (event?.persisted) handlers.onRestore?.();
  };
  targetWindow.addEventListener('pagehide', handlePageHide);
  targetWindow.addEventListener('pageshow', handlePageShow);
  return () => {
    targetWindow.removeEventListener('pagehide', handlePageHide);
    targetWindow.removeEventListener('pageshow', handlePageShow);
  };
}

function generateRequestId() {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `req-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

/** Closes the message that is shown now. */
let closeOpenNotice = null;

/**
 * Renders an authentic Mac OS 9 Platinum modal alert dialog when AfterTalk is
 * already open in another tab (or closing during handoff). Respects Light and
 * Dark Platinum themes via `/demo/index.html` CSS custom properties.
 *
 * @param {string} [initialTitle]
 * @param {string} [initialBody]
 */
export function showProfileNotice(
  initialTitle = 'AfterTalk is open in another tab',
  initialBody = 'AfterTalk runs in one tab at a time to protect your saved data, P2P identity, and virtual network state.',
) {
  // A new message replaces the one before it, which must give the page back first.
  closeOpenNotice?.();

  const overlay = document.createElement('div');
  overlay.id = 'profile-lock-overlay';
  overlay.className = 'profile-lock-overlay';
  overlay.dataset.domSurface = 'profile-lock';
  overlay.setAttribute('role', 'alertdialog');
  overlay.setAttribute('aria-modal', 'true');
  overlay.setAttribute('aria-labelledby', 'profile-lock-title');
  overlay.setAttribute('aria-describedby', 'profile-lock-body');

  const isDark = document.documentElement?.dataset?.theme === 'dark';
  const iconLight = './assets/Icons/app-icon.png';
  const iconDark = './assets/Icons/app-icon-dark.png';

  overlay.innerHTML = `
    <div class="mac-window is-active profile-lock-dialog">
      <div class="mac-titlebar profile-lock-titlebar">
        <div class="mac-title-stripes"></div>
        <span class="mac-title-text">AfterTalk</span>
        <div class="mac-title-stripes"></div>
      </div>
      <div class="profile-lock-content">
        <div class="profile-lock-row">
          <img
            class="profile-lock-icon"
            src="${isDark ? iconDark : iconLight}"
            data-light-src="${iconLight}"
            data-dark-src="${iconDark}"
            alt=""
            width="48"
            height="48"
          />
          <div class="profile-lock-copy">
            <h1 id="profile-lock-title" class="profile-lock-title"></h1>
            <p id="profile-lock-body" class="profile-lock-body"></p>
            <div id="profile-lock-status" class="profile-lock-status hidden" role="status" aria-live="polite"></div>
          </div>
        </div>
        <div class="profile-lock-actions">
          <button id="profile-lock-cancel-btn" type="button" class="plat-btn hidden">Cancel</button>
          <button id="profile-lock-action-btn" type="button" class="plat-btn plat-btn-default">Open Here</button>
        </div>
      </div>
    </div>
  `;

  const titleEl = overlay.querySelector('#profile-lock-title');
  const bodyEl = overlay.querySelector('#profile-lock-body');
  const statusEl = overlay.querySelector('#profile-lock-status');
  const actionBtn = overlay.querySelector('#profile-lock-action-btn');
  const cancelBtn = overlay.querySelector('#profile-lock-cancel-btn');

  titleEl.textContent = initialTitle;
  bodyEl.textContent = initialBody;

  const covered = [...document.body.children].filter(
    (el) => el instanceof HTMLElement && !el.inert && el !== overlay,
  );
  for (const el of covered) el.inert = true;

  document.body.appendChild(overlay);
  actionBtn.focus();

  const close = () => {
    if (closeOpenNotice !== close) return;
    closeOpenNotice = null;
    overlay.remove();
    for (const el of covered) el.inert = false;
  };
  closeOpenNotice = close;

  return {
    element: overlay,
    onRequest(action) {
      actionBtn.onclick = action;
    },
    /** Makes this a question with a Cancel button, which is the default. */
    onCancel(action) {
      cancelBtn.onclick = action;
      cancelBtn.classList.remove('hidden');
      cancelBtn.classList.add('plat-btn-default');
      actionBtn.classList.remove('plat-btn-default');
      cancelBtn.focus();
    },
    title(text) {
      titleEl.textContent = text;
    },
    body(text) {
      bodyEl.textContent = text;
    },
    buttonLabel(text) {
      actionBtn.textContent = text;
    },
    wait(message) {
      actionBtn.disabled = true;
      statusEl.textContent = message;
      statusEl.classList.toggle('hidden', !message);
    },
    retry(message) {
      actionBtn.disabled = false;
      statusEl.textContent = message;
      statusEl.classList.toggle('hidden', !message);
    },
    close,
  };
}

/**
 * Asks whether to erase what the demo saved in this browser.
 *
 * @returns {Promise<boolean>}
 */
export function confirmErase({ showNotice = showProfileNotice } = {}) {
  return new Promise((resolve) => {
    const notice = showNotice(
      'Erase everything the demo has saved?',
      'The link you opened asks for this. Your shared files, settings, saved servers, trusted peers and '
        + 'P2P identity in this browser will be lost. You can\u2019t undo this.',
    );
    const answer = (isConfirmed) => {
      notice.close();
      resolve(isConfirmed);
    };
    notice.buttonLabel('Erase');
    notice.onRequest(() => answer(true));
    notice.onCancel(() => answer(false));
  });
}

function readSessionValue(storage, key) {
  try {
    return storage?.getItem?.(key) ?? null;
  } catch {
    return null;
  }
}

function writeSessionValue(storage, key, val) {
  try {
    storage?.setItem?.(key, val);
  } catch {}
}

function removeSessionValue(storage, key) {
  try {
    storage?.removeItem?.(key);
  } catch {}
}

/**
 * Acquires exclusive browser profile ownership before booting AfterTalk WASM or
 * any Classic Mac emulator. If another tab holds the profile lock, displays the
 * Platinum "AfterTalk is open in another tab" modal and waits until either the
 * user clicks "Open Here" (triggering a clean BroadcastChannel handoff) or the
 * other tab closes.
 *
 * Returns a callable `registerHandoff(stop)` function augmented with:
 * - `.release()`: releases the Web Lock and closes the handoff channel
 * - `.profile`: resolved profile configuration
 * - `.lockName`: active Web Lock name
 * - `.setPageCacheFlush(fn)`: optional synchronous/async flush callback on bfcache hide
 *
 * @param {object} [opts]
 */
export async function enterBrowserProfile(opts = {}) {
  const profile = opts.profileConfig ?? resolveProfileConfig(opts.search ?? globalThis.location?.search ?? '');
  const locks = opts.locks !== undefined ? opts.locks : defaultLockManager();
  const BroadcastChannelImpl = opts.BroadcastChannelImpl !== undefined
    ? opts.BroadcastChannelImpl
    : (globalThis.BroadcastChannel ?? null);
  const sessionStorageImpl = opts.sessionStorageImpl !== undefined
    ? opts.sessionStorageImpl
    : (globalThis.sessionStorage ?? null);
  const showNotice = opts.showNotice ?? showProfileNotice;
  const registerPageCache = opts.onPageCache ?? onProfilePageCache;
  const reload = opts.reload ?? (() => globalThis.location?.reload?.());
  const requestTimeoutMs = opts.requestTimeoutMs ?? 6000;
  const closingTimeoutMs = opts.closingTimeoutMs ?? 60000;
  const onStateChange = opts.onStateChange ?? (() => {});

  const { lockName, channelName, reclaimKey } = profile;
  const channel = BroadcastChannelImpl ? new BroadcastChannelImpl(channelName) : null;

  const requestedReclaim = Boolean(readSessionValue(sessionStorageImpl, reclaimKey));
  if (requestedReclaim) removeSessionValue(sessionStorageImpl, reclaimKey);

  onStateChange('acquiring', profile);
  let lock = await acquireResourceLock(lockName, { ifAvailable: true, locks });

  if (!lock) {
    onStateChange('blocked', profile);
    const notice = showNotice();
    lock = await new Promise((resolve) => {
      let timer = null;
      let request = '';

      const clearTimer = () => {
        if (timer !== null) {
          clearTimeout(timer);
          timer = null;
        }
      };

      const attempt = async (ask) => {
        const held = await acquireResourceLock(lockName, { ifAvailable: true, locks });
        if (held) {
          clearTimer();
          if (channel) channel.onmessage = null;
          notice.close();
          resolve(held);
          return;
        }

        if (ask && channel) {
          request = generateRequestId();
          channel.postMessage({ type: 'request', request });
          clearTimer();
          timer = setTimeout(() => {
            notice.retry('The other tab does not answer. Close it and try again.');
          }, requestTimeoutMs);
        } else {
          notice.retry('AfterTalk is still open in another tab. Close it and try again.');
        }
      };

      const requestHandoff = () => {
        notice.wait('Contacting the other tab…');
        void attempt(true).catch(() => {
          notice.retry('Couldn’t open AfterTalk in this tab. Try again.');
        });
      };

      notice.onRequest(requestHandoff);
      if (requestedReclaim) requestHandoff();

      if (channel) {
        channel.onmessage = ({ data }) => {
          if (!data || data.request !== request) return;
          clearTimer();
          if (data.type === 'closing') {
            notice.wait('Waiting for the other tab to save and close…');
            timer = setTimeout(() => {
              notice.retry('The other tab is still open. Close it and try again.');
            }, closingTimeoutMs);
          } else if (data.type === 'closed') {
            void attempt(false).catch(() => {
              notice.retry('Couldn’t open AfterTalk in this tab. Try again.');
            });
          } else if (data.type === 'failed') {
            notice.retry('The other tab couldn’t save. Check it and try again.');
          }
        };
      }
    });
  }

  onStateChange('active', profile);

  const held = lock;
  let releasedPromise = null;
  let pageCacheFlush = null;
  let detachPageCache = () => {};

  const release = () => {
    if (!releasedPromise) {
      releasedPromise = (async () => {
        detachPageCache();
        if (channel) {
          channel.onmessage = null;
          try { channel.close(); } catch {}
        }
        await held.release();
      })();
    }
    return releasedPromise;
  };

  detachPageCache = registerPageCache({
    onPersist() {
      void Promise.resolve()
        .then(() => pageCacheFlush?.())
        .catch(() => {})
        .finally(() => release());
    },
    onRestore() {
      reload();
    },
  });

  /**
   * Registers the active tab's shutdown/flush callback invoked when another tab
   * clicks "Open Here" and requests graceful handoff over BroadcastChannel.
   *
   * @param {() => Promise<void>|void} stop Fails when something could not be saved. The error says in
   *   `hasEndedSession` whether the session was over by then.
   */
  const registerHandoff = (stop) => {
    if (releasedPromise || !channel) return;
    let closingPromise = null;

    channel.onmessage = ({ data }) => {
      if (!data || data.type !== 'request' || typeof data.request !== 'string') return;
      const reqId = data.request;
      const reply = (type) => {
        try {
          channel.postMessage({ type, request: reqId });
        } catch {}
      };

      reply('closing');

      if (!closingPromise) {
        onStateChange('closing', profile);
        closingPromise = Promise.resolve().then(async () => {
          const notice = showNotice(
            'Closing this session',
            'Another tab requested AfterTalk. Saving your data and disconnecting cleanly…',
          );
          notice.wait('Saving your data…');
          try {
            await stop();
          } catch (error) {
            notice.title('Couldn’t save everything');
            notice.retry('');
            if (error?.hasEndedSession) {
              notice.body('This browser has no room for the last changes. AfterTalk has stopped in this tab. '
                + 'Reload it to go on with what was saved.');
              notice.buttonLabel?.('Reload');
              notice.onRequest(() => reload());
            } else {
              notice.body('AfterTalk stays open in this tab so you do not lose unsaved changes.');
              notice.buttonLabel?.('OK');
              notice.onRequest(() => notice.close());
            }
            onStateChange('active', profile);
            throw error;
          }
          notice.title('AfterTalk is open in another tab');
          notice.body('Your data was saved and AfterTalk moved to another tab. Click Open Here to switch back.');
          notice.retry('');
          notice.onRequest(() => {
            writeSessionValue(sessionStorageImpl, reclaimKey, '1');
            reload();
          });
          onStateChange('handed-off', profile);
          // Release lock BEFORE posting 'closed' so the requester acquires it immediately.
          // Keep channel open just long enough to send 'closed', then close it.
          detachPageCache();
          channel.onmessage = null;
          await held.release();
          reply('closed');
          try { channel.close(); } catch {}
          releasedPromise = Promise.resolve();
        });

        void closingPromise.catch((error) => {
          console.error('[AfterTalk Profile] handoff failed:', error);
          reply('failed');
          closingPromise = null;
        });
      } else {
        // Concurrent request while already closing: notify once closing completes.
        void closingPromise.then(
          () => reply('closed'),
          () => reply('failed'),
        );
      }
    };
  };

  return Object.assign(registerHandoff, {
    release,
    profile,
    lockName,
    setPageCacheFlush(fn) {
      pageCacheFlush = fn;
    },
  });
}
