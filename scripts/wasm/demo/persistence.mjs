// persistence.mjs
// Browser persistence manager for AfterTalk `/demo/`:
// - IndexedDB-backed hydration & incremental debounced/explicit flush for
//   `wasi-shim.js`'s virtual filesystem (UserDefaults plist, NodeIdentity,
//   TrustStore, SavedServerStore, AfterTalk Shared virtual volume, etc.)
// - Metadata store for Classic Mac PRAM snapshots, Wisp settings, and P2P bridge ID
// - Profile-scoped `localStorage` wrapper (or in-memory storage for `?ephemeral=1`)
// - Clean `reset()` clearing IndexedDB + profile-scoped `localStorage`

const DB_VERSION = 1;
const STORE_VFS = 'vfs';
const STORE_META = 'meta';

/**
 * Clones a VFS node's extended attributes (`Map<string, Uint8Array>` or plain
 * `{ [name]: Uint8Array }` record) into a structured-clone-safe plain object,
 * returning `undefined` when no attributes are present.
 *
 * @param {Map<string, Uint8Array>|Record<string, Uint8Array>|undefined|null} raw
 */
function cloneXattrs(raw) {
  if (!raw || typeof raw !== 'object') return undefined;
  const entries = raw instanceof Map ? Array.from(raw.entries()) : Object.entries(raw);
  if (entries.length === 0) return undefined;
  const out = {};
  let count = 0;
  for (const [k, v] of entries) {
    if (!k || v === undefined || v === null) continue;
    out[String(k)] = v instanceof Uint8Array ? v.slice() : new Uint8Array(v);
    count++;
  }
  return count > 0 ? out : undefined;
}

/**
 * Returns `true` if a normalized WASI VFS path should be persisted to IndexedDB.
 * Excludes transient scratch paths (`/tmp`, `/dev`, and root `/`), while persisting
 * all home/config/data/app-state paths (`/home/aftertalk/...`, etc.).
 *
 * @param {string} path
 */
export function shouldPersistPath(path) {
  if (!path || typeof path !== 'string') return false;
  if (path === '/') return false;
  if (path === '/tmp' || path.startsWith('/tmp/')) return false;
  if (path === '/dev' || path.startsWith('/dev/')) return false;
  if (path === '/Volumes' || path.startsWith('/Volumes/')) return false;
  return true;
}

/** Copies what is stored of a `wasi-shim.js` node, as it is now. */
function storedRecord(path, node) {
  const record = {
    path,
    type: node.type,
    data: node.type === 'file' ? (node.data ? node.data.slice() : new Uint8Array(0)) : undefined,
    mtime: String(node.mtime ?? '0'),
  };
  const xattrs = cloneXattrs(node.xattrs);
  if (xattrs) record.xattrs = xattrs;
  return record;
}

/** A file that changes this soon after it was stored is still being written. */
const STILL_WRITTEN_MS = 1000;

/** How many files that do not fit are tried one by one before the rest waits for the next time. */
const MOST_MISSES = 20;

const recordSize = (record) => (record.data?.byteLength ?? 0)
  + Object.values(record.xattrs ?? {}).reduce((sum, value) => sum + (value?.byteLength ?? value?.length ?? 0), 0);

const isStorageFull = (err) => err?.name === 'QuotaExceededError';

/**
 * In-memory persistence backend implementing the exact same async contract as
 * `createIndexedDBBackend`, used for `?ephemeral=1` mode and Node unit tests.
 */
export function createMemoryPersistenceBackend() {
  const vfs = new Map();
  const meta = new Map();
  let closed = false;

  return {
    kind: 'memory',
    async open() {
      closed = false;
    },
    async getAllVfs() {
      const out = [];
      for (const rec of vfs.values()) {
        const xattrs = cloneXattrs(rec.xattrs);
        const item = {
          path: rec.path,
          type: rec.type,
          data: rec.data ? rec.data.slice() : undefined,
          mtime: rec.mtime,
        };
        if (xattrs) item.xattrs = xattrs;
        out.push(item);
      }
      return out;
    },
    async applyVfsBatch(puts, deletes) {
      if (closed) return;
      for (const delPath of deletes) {
        vfs.delete(delPath);
      }
      for (const rec of puts) {
        const xattrs = cloneXattrs(rec.xattrs);
        const stored = {
          path: rec.path,
          type: rec.type,
          data: rec.data ? new Uint8Array(rec.data).slice() : undefined,
          mtime: String(rec.mtime ?? '0'),
        };
        if (xattrs) stored.xattrs = xattrs;
        vfs.set(rec.path, stored);
      }
    },
    async getMeta(key) {
      if (!meta.has(key)) return undefined;
      const val = meta.get(key);
      return val instanceof Uint8Array ? val.slice() : val;
    },
    async setMeta(key, value) {
      if (closed) return;
      meta.set(key, value instanceof Uint8Array ? value.slice() : value);
    },
    async deleteMeta(key) {
      if (closed) return;
      meta.delete(key);
    },
    async clearAll() {
      vfs.clear();
      meta.clear();
    },
    async close() {
      closed = true;
    },
    // Test inspection helper
    _dump() {
      return { vfs: new Map(vfs), meta: new Map(meta) };
    },
  };
}

function idbRequest(req) {
  return new Promise((resolve, reject) => {
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error || new Error('IndexedDB request failed'));
  });
}

function idbTransactionDone(tx) {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error || new Error('IndexedDB transaction failed'));
    tx.onabort = () => reject(tx.error || new Error('IndexedDB transaction aborted'));
  });
}

/**
 * Real browser IndexedDB backend storing VFS nodes (`vfs`) and demo metadata
 * (`meta`) inside a profile-scoped database.
 *
 * @param {string} dbName
 * @param {IDBFactory} [idb]
 */
export function createIndexedDBBackend(dbName, idb = globalThis.indexedDB) {
  let db = null;

  async function ensureOpen() {
    if (db) return db;
    if (!idb) throw new Error('IndexedDB is unavailable');
    db = await new Promise((resolve, reject) => {
      const req = idb.open(dbName, DB_VERSION);
      req.onupgradeneeded = () => {
        const database = req.result;
        if (!database.objectStoreNames.contains(STORE_VFS)) {
          database.createObjectStore(STORE_VFS, { keyPath: 'path' });
        }
        if (!database.objectStoreNames.contains(STORE_META)) {
          database.createObjectStore(STORE_META, { keyPath: 'key' });
        }
      };
      req.onsuccess = () => {
        const database = req.result;
        database.onversionchange = () => {
          try { database.close(); } catch {}
          if (db === database) db = null;
        };
        resolve(database);
      };
      req.onerror = () => reject(req.error || new Error(`Failed to open IndexedDB "${dbName}"`));
      req.onblocked = () => reject(new Error(`IndexedDB "${dbName}" open blocked`));
    });
    return db;
  }

  return {
    kind: 'indexeddb',
    dbName,
    async open() {
      await ensureOpen();
    },
    async getAllVfs() {
      const database = await ensureOpen();
      const tx = database.transaction(STORE_VFS, 'readonly');
      const rows = await idbRequest(tx.objectStore(STORE_VFS).getAll());
      return (rows || []).map((rec) => {
        const xattrs = cloneXattrs(rec.xattrs);
        const item = {
          path: rec.path,
          type: rec.type,
          data: rec.data ? (rec.data instanceof Uint8Array ? rec.data : new Uint8Array(rec.data)) : undefined,
          mtime: rec.mtime,
        };
        if (xattrs) item.xattrs = xattrs;
        return item;
      });
    },
    async applyVfsBatch(puts, deletes) {
      if (puts.length === 0 && deletes.length === 0) return;
      const database = await ensureOpen();
      const tx = database.transaction(STORE_VFS, 'readwrite');
      const store = tx.objectStore(STORE_VFS);
      for (const delPath of deletes) {
        store.delete(delPath);
      }
      for (const rec of puts) {
        const xattrs = cloneXattrs(rec.xattrs);
        const stored = {
          path: rec.path,
          type: rec.type,
          data: rec.data ? new Uint8Array(rec.data) : undefined,
          mtime: String(rec.mtime ?? '0'),
        };
        if (xattrs) stored.xattrs = xattrs;
        store.put(stored);
      }
      await idbTransactionDone(tx);
    },
    async getMeta(key) {
      const database = await ensureOpen();
      const tx = database.transaction(STORE_META, 'readonly');
      const row = await idbRequest(tx.objectStore(STORE_META).get(key));
      return row ? row.value : undefined;
    },
    async setMeta(key, value) {
      const database = await ensureOpen();
      const tx = database.transaction(STORE_META, 'readwrite');
      tx.objectStore(STORE_META).put({ key, value });
      await idbTransactionDone(tx);
    },
    async deleteMeta(key) {
      const database = await ensureOpen();
      const tx = database.transaction(STORE_META, 'readwrite');
      tx.objectStore(STORE_META).delete(key);
      await idbTransactionDone(tx);
    },
    async clearAll() {
      if (db) {
        try { db.close(); } catch {}
        db = null;
      }
      if (!idb) return;
      await new Promise((resolve) => {
        const req = idb.deleteDatabase(dbName);
        req.onsuccess = () => resolve();
        req.onerror = () => resolve();
        req.onblocked = () => resolve();
      });
    },
    async close() {
      if (db) {
        try { db.close(); } catch {}
        db = null;
      }
    },
  };
}

/**
 * Coordinates profile-scoped IndexedDB VFS hydration, dirty-tracked debounced
 * and explicit flushes, metadata persistence (PRAM, Wisp, P2P bridge ID), and
 * profile-scoped `localStorage` access.
 */
export class DemoPersistenceStore {
  /**
   * @param {object} opts
   * @param {object} opts.profileConfig - Result of `resolveProfileConfig()`
   * @param {object} [opts.backend] - Injectable backend (tests)
   * @param {Storage|null} [opts.storage] - Injectable localStorage (tests)
   * @param {number} [opts.debounceMs=250]
   * @param {number} [opts.retryMs=5000] Wait before changes that could not be saved are tried again
   * @param {(err: unknown) => void} [opts.onError]
   * @param {(paths: string[]) => void} [opts.onUnsaved] Called with the files that could not be saved each time
   *   that is found out, and with an empty list once everything is saved
   */
  constructor(opts) {
    this.profile = opts.profileConfig;
    this.ephemeral = Boolean(this.profile?.ephemeral);
    this.storagePrefix = this.profile?.storagePrefix || '';
    this.debounceMs = typeof opts.debounceMs === 'number' ? opts.debounceMs : 250;
    this.retryMs = typeof opts.retryMs === 'number' ? opts.retryMs : 5000;
    this.onError = opts.onError || ((err) => console.warn('[AfterTalk Persistence]', err));
    this.onUnsaved = opts.onUnsaved || (() => {});

    this._storage = this.ephemeral
      ? null
      : (opts.storage !== undefined ? opts.storage : (globalThis.localStorage ?? null));
    this._memoryStorage = new Map();

    if (opts.backend) {
      this._backend = opts.backend;
    } else if (this.ephemeral || !globalThis.indexedDB) {
      this._backend = createMemoryPersistenceBackend();
    } else {
      this._backend = createIndexedDBBackend(this.profile.dbName, globalThis.indexedDB);
    }

    this._dirtyPuts = new Map();
    this._dirtyDeletes = new Set();
    // New path to old paths of renamed files. An old one is deleted only together with storing the new one.
    this._renamedFrom = new Map();
    this._hasUnsaved = false;
    // When each file was stored, its node, its size and whether it was complete. `_cutOff` has the files that were
    // still being written then: what is stored of those is cut off.
    this._stored = new Map();
    // Files whose content came in one go, so that it is never cut off.
    this._complete = new Set();
    this._cutOff = new Set();
    this._flushTimer = null;
    this._flushPromise = null;
    this._beforeFlush = null;
    this._opened = false;
    this._resetting = false;

    this.stats = {
      hydratedEntries: 0,
      flushes: 0,
      putsCommitted: 0,
      deletesCommitted: 0,
    };
  }

  get backendKind() {
    return this._backend.kind;
  }

  /** Whether nothing will be kept although the visitor did not ask for that (`?ephemeral=1`). */
  get isUnexpectedlyTemporary() {
    return !this.ephemeral && this._backend.kind === 'memory';
  }

  async open() {
    if (this._opened) return;
    try {
      await this._backend.open();
      this._opened = true;
    } catch (err) {
      this.onError(err);
      // Fall back gracefully to in-memory backend (e.g. private browsing restrictions).
      this._backend = createMemoryPersistenceBackend();
      await this._backend.open();
      this._opened = true;
    }
  }

  /**
   * Registers a synchronous or async hook executed right before each flush
   * (e.g. calling `aftertalk_flush_persistence()` in WASM so `UserDefaults`
   * flushes its plist into the VFS before IndexedDB commits).
   * @param {(() => Promise<void>|void)|null} fn
   */
  setBeforeFlush(fn) {
    this._beforeFlush = fn;
  }

  /**
   * Hydrates `wasi-shim.js`'s in-memory VFS from IndexedDB BEFORE instantiating
   * or starting `AfterTalkGUI.wasm`.
   * @param {{ hydrateEntries: (entries: Array<object>) => void }} wasi
   */
  async hydrateVfs(wasi) {
    await this.open();
    const entries = await this._backend.getAllVfs();
    const filtered = entries.filter((e) => shouldPersistPath(e.path));
    // Hydrate directories before files (shortest path first) so parent nodes always exist.
    filtered.sort((a, b) => {
      if (a.type !== b.type) return a.type === 'dir' ? -1 : 1;
      return a.path.length - b.path.length || a.path.localeCompare(b.path);
    });
    wasi.hydrateEntries(filtered);
    this.stats.hydratedEntries = filtered.length;
    return filtered.length;
  }

  /**
   * Records a VFS mutation emitted by `wasi-shim.js` and schedules a debounced
   * IndexedDB commit.
   * @param {{ op: 'put'|'delete', path: string, from?: string, isComplete?: boolean, node?: { type: string, data?: Uint8Array, mtime?: bigint|string|number, xattrs?: Map<string, Uint8Array>|Record<string, Uint8Array> } }} event
   */
  recordVfsMutation(event) {
    if (this._resetting || !event || !shouldPersistPath(event.path)) return;
    const { op, path, node, from, isComplete } = event;
    if (op === 'delete') {
      this._dirtyPuts.delete(path);
      this._dirtyDeletes.add(path);
    } else if (op === 'put' && node) {
      this._dirtyDeletes.delete(path);
      // Only the node: a file is written in small pieces, and copying all of it for each one would block the page.
      this._dirtyPuts.set(path, node);
      if (isComplete) this._complete.add(path);
      else this._complete.delete(path);
      const stored = this._stored.get(path);
      if (stored) {
        // What is stored is a complete older version when it was stored as one, or when the file is replaced or
        // started again.
        if (stored.isComplete || stored.node !== node || (node.data?.length ?? 0) < stored.size) this._stored.delete(path);
        else if (performance.now() - stored.time < STILL_WRITTEN_MS) this._cutOff.add(path);
      }
      if (from) {
        this._renamedFrom.set(path, new Set([
          ...(this._renamedFrom.get(path) ?? []), from, ...(this._renamedFrom.get(from) ?? []),
        ]));
      }
    } else {
      return;
    }
    this._scheduleFlush();
  }

  _scheduleFlush(delayMs = this.debounceMs) {
    if (this._flushTimer !== null || this._resetting) return;
    this._flushTimer = setTimeout(() => {
      this._flushTimer = null;
      void this.flush();
    }, delayMs);
  }

  _cancelTimer() {
    if (this._flushTimer !== null) {
      clearTimeout(this._flushTimer);
      this._flushTimer = null;
    }
  }

  /**
   * Flushes any pending WASM persistence state (`beforeFlush`) and commits all
   * dirty VFS puts/deletes to IndexedDB. Coalesces concurrent callers cleanly.
   *
   * @returns {Promise<boolean>} `false` when a change could not be saved. It is kept and tried again.
   */
  async flush() {
    if (this._resetting) return true;
    this._cancelTimer();

    if (this._flushPromise) {
      await this._flushPromise;
      // If more mutations arrived while the prior flush was running, flush them too.
      if (this._dirtyPuts.size > 0 || this._dirtyDeletes.size > 0) {
        return this.flush();
      }
      return true;
    }

    const run = async () => {
      await this.open();
      try {
        await this._beforeFlush?.();
      } catch (err) {
        this.onError(err);
      }
      // Cancel any debounce timer scheduled by mutations inside beforeFlush()
      // since the loop below commits them immediately.
      this._cancelTimer();

      // What changes while this is stored has started the timer again, so a long copy isn't stored without a pause.
      if (!this._resetting && (this._dirtyPuts.size > 0 || this._dirtyDeletes.size > 0)) {
        const nodes = new Map(this._dirtyPuts);
        const deletes = new Set(this._dirtyDeletes);
        this._dirtyPuts.clear();
        this._dirtyDeletes.clear();
        const error = await this._commit(nodes, deletes);
        if (error) {
          this.onError(error);
          // Still to do, except what has changed again.
          const changed = (path) => this._dirtyPuts.has(path) || this._dirtyDeletes.has(path);
          for (const [path, node] of nodes) if (!changed(path)) this._dirtyPuts.set(path, node);
          for (const path of deletes) if (!changed(path)) this._dirtyDeletes.add(path);
          this._scheduleFlush(this.retryMs);
          this._hasUnsaved = true;
          this.onUnsaved(Array.from(nodes.keys()));
          return false;
        }
        if (this._dirtyPuts.size === 0) this._renamedFrom.clear();
        if (this._hasUnsaved) {
          this._hasUnsaved = false;
          this.onUnsaved([]);
        }
      }
      return true;
    };

    this._flushPromise = run();
    try {
      return await this._flushPromise;
    } finally {
      this._flushPromise = null;
    }
  }

  /**
   * Stores changes, and removes each from `nodes` or `deletes` once it is stored. When the storage is full, one
   * big file must not keep the others from being saved, so then as many as possible are stored, smallest first.
   * @returns {Promise<unknown>} The error when something could not be stored
   */
  async _commit(nodes, deletes) {
    const complete = new Set(this._complete);
    const apply = async (units, otherDeletes = []) => {
      const puts = units.map((unit) => unit.record);
      const gone = [...otherDeletes, ...units.flatMap((unit) => unit.deletes)];
      await this._backend.applyVfsBatch(puts, gone);
      for (const { path, type, data } of puts) {
        if (type === 'file') {
          this._stored.set(path, {
            time: performance.now(), node: nodes.get(path), size: data.length, isComplete: complete.has(path),
          });
        }
        nodes.delete(path);
        this._cutOff.delete(path);
      }
      for (const path of gone) {
        deletes.delete(path);
        this._cutOff.delete(path);
        this._stored.delete(path);
        if (!this._dirtyPuts.has(path)) this._complete.delete(path);
      }
      this.stats.flushes++;
      this.stats.putsCommitted += puts.length;
      this.stats.deletesCommitted += gone.length;
    };

    const freeDeletes = new Set(deletes);
    const units = Array.from(nodes, ([path, node]) => {
      const oldPaths = Array.from(this._renamedFrom.get(path) ?? []).filter((old) => freeDeletes.delete(old));
      return { record: storedRecord(path, node), deletes: oldPaths };
    });
    try {
      await apply(units, freeDeletes);
      return null;
    } catch (err) {
      if (!isStorageFull(err)) return err;
    }

    units.sort((a, b) => recordSize(a.record) - recordSize(b.record));
    let misses = 0;
    /** Stores what fits of `some`, and returns the error when something does not. */
    const applyWhatFits = async (some) => {
      try {
        if (some.length > 0) await apply(some);
        return null;
      } catch (err) {
        if (!isStorageFull(err)) throw err;
        // A later file can still fit where it replaces an older copy, but trying each of thousands takes too long.
        if (some.length === 1 || misses >= MOST_MISSES) {
          misses++;
          return err;
        }
        const half = some.length >> 1;
        const first = await applyWhatFits(some.slice(0, half));
        return (await applyWhatFits(some.slice(half))) ?? first;
      }
    };
    try {
      if (freeDeletes.size > 0) await apply([], freeDeletes);
      const error = await applyWhatFits(units);
      // The first part of a big file gives up its room when something smaller needs it.
      const left = units.filter(({ record }) => nodes.has(record.path));
      const cutOff = left.filter(({ record }, i) => i > 0 && this._cutOff.has(record.path)
        && !this._cutOff.has(left[0].record.path)).map(({ record }) => record.path);
      if (cutOff.length === 0) return error;
      await apply([], cutOff);
      misses = 0;
      return await applyWhatFits(left);
    } catch (err) {
      return err;
    }
  }

  // --- Metadata Store (PRAM, Wisp preference, P2P bridge peerId, UI prefs) ---

  async getMeta(key) {
    await this.open();
    try {
      return await this._backend.getMeta(key);
    } catch (err) {
      this.onError(err);
      return undefined;
    }
  }

  async setMeta(key, value) {
    if (this._resetting) return;
    await this.open();
    try {
      await this._backend.setMeta(key, value);
    } catch (err) {
      this.onError(err);
    }
  }

  async deleteMeta(key) {
    if (this._resetting) return;
    await this.open();
    try {
      await this._backend.deleteMeta(key);
    } catch (err) {
      this.onError(err);
    }
  }

  // --- Profile-Scoped Synchronous Key/Value Storage (`localStorage`) ---

  _scopedKey(key) {
    return `${this.storagePrefix}${key}`;
  }

  getStorage(key) {
    const fullKey = this._scopedKey(key);
    if (!this._storage) {
      return this._memoryStorage.has(fullKey) ? this._memoryStorage.get(fullKey) : null;
    }
    try {
      return this._storage.getItem(fullKey);
    } catch {
      return this._memoryStorage.has(fullKey) ? this._memoryStorage.get(fullKey) : null;
    }
  }

  setStorage(key, value) {
    if (this._resetting) return;
    const fullKey = this._scopedKey(key);
    const str = String(value);
    if (!this._storage) {
      this._memoryStorage.set(fullKey, str);
      return;
    }
    try {
      this._storage.setItem(fullKey, str);
    } catch {
      this._memoryStorage.set(fullKey, str);
    }
  }

  removeStorage(key) {
    const fullKey = this._scopedKey(key);
    this._memoryStorage.delete(fullKey);
    if (!this._storage) return;
    try {
      this._storage.removeItem(fullKey);
    } catch {}
  }

  /** The part of `Storage` that the peer bridge uses, kept with the rest of this profile. */
  scopedStorage() {
    return {
      getItem: (key) => this.getStorage(key),
      setItem: (key, value) => this.setStorage(key, value),
      removeItem: (key) => this.removeStorage(key),
    };
  }

  /**
   * Clears all persisted IndexedDB VFS/meta entries and all profile-scoped
   * `localStorage` keys for the current profile.
   */
  async reset() {
    this._resetting = true;
    this._cancelTimer();
    if (this._flushPromise) {
      try { await this._flushPromise; } catch {}
    }
    this._dirtyPuts.clear();
    this._dirtyDeletes.clear();
    this._memoryStorage.clear();

    if (this._storage) {
      try {
        const toRemove = [];
        const len = this._storage.length || 0;
        for (let i = 0; i < len; i++) {
          const k = this._storage.key(i);
          if (!k) continue;
          if (this.storagePrefix) {
            if (k.startsWith(this.storagePrefix)) toRemove.push(k);
          } else {
            // Default profile: remove AfterTalk keys without touching named profiles.
            const isNamedProfileKey = k.startsWith('aftertalk.profile.');
            if (!isNamedProfileKey && (/^(aftertalk|AfterTalk)\./.test(k))) {
              toRemove.push(k);
            }
          }
        }
        for (const k of toRemove) {
          this._storage.removeItem(k);
        }
      } catch (err) {
        this.onError(err);
      }
    }

    try {
      await this._backend.clearAll();
    } catch (err) {
      this.onError(err);
    }
    this._opened = false;
    this._resetting = false;
  }

  async close() {
    while (await this.flush() && (this._dirtyPuts.size > 0 || this._dirtyDeletes.size > 0));
    this._cancelTimer(); // no retry after the database is closed
    try {
      await this._backend.close();
    } catch (err) {
      this.onError(err);
    }
    this._opened = false;
  }
}
