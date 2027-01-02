// fs-access-bridge.mjs
// Browser File System Access API (`window.showDirectoryPicker()`) bridge for
// sharing real local folders from the user's computer over AFP 2.2 in the
// AfterTalk WebAssembly demo (`/demo/`).
//
// Preserves Classic Mac resource forks and 32-byte HFS FinderInfo via standard
// RFC 1740 / macOS AppleDouble v2 (`._<name>`) sidecar files when writable,
// hiding `._*` sidecars from AFP directory listings while transparently exposing
// their resource fork and FinderInfo metadata to Classic Mac AFP clients.

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

/** RFC 1740 AppleDouble magic number (`0x00051607`). */
export const APPLEDOUBLE_MAGIC = 0x00051607;
/** AppleDouble format version 2 (`0x00020000`). */
export const APPLEDOUBLE_VERSION = 0x00020000;
/** AppleDouble entry ID 2: Resource Fork. */
export const APPLEDOUBLE_ENTRY_RESOURCE_FORK = 2;
/** AppleDouble entry ID 9: 32-byte Classic Mac FinderInfo (`FInfo` + `FXInfo`). */
export const APPLEDOUBLE_ENTRY_FINDER_INFO = 9;

const APPLEDOUBLE_FILLER = textEncoder.encode('Mac OS X        ');

/**
 * Structured error thrown by `FileSystemAccessBridge` with deterministic error
 * codes mapped directly to AFP result codes in `WASIFSAccessVolume.swift`.
 */
export class FSAccessError extends Error {
  constructor(code, message) {
    super(message || code);
    this.name = 'FSAccessError';
    this.code = code;
  }
}

/**
 * Returns `true` if `name` is an AppleDouble sidecar filename (`._<base>`).
 */
export function isAppleDoubleName(name) {
  return typeof name === 'string' && name.startsWith('._') && name.length > 2;
}

/**
 * Returns `true` if the host hides `name` because it starts with a period. Macs don't see such files. Their
 * own names that start with one arrive here as `%2e...` (`AFPBrowserFolderName` in `Sources/AFPServer`).
 */
export function isHiddenName(name) {
  return name.startsWith('.');
}

/**
 * Returns the AppleDouble sidecar filename (`._<name>`) for a base entry name.
 */
export function sidecarNameFor(name) {
  return `._${name}`;
}

/**
 * Feature-detects the Chromium File System Access API (`window.showDirectoryPicker`).
 */
export function isFileSystemAccessSupported(win = typeof window !== 'undefined' ? window : undefined) {
  return Boolean(win && typeof win.showDirectoryPicker === 'function');
}

/**
 * Encodes a `Uint8Array` to standard Base64 (used only for tiny 32-byte FinderInfo
 * fields inside JSON metadata; fork payloads transfer as raw binary buffers).
 */
export function bytesToBase64(bytes) {
  if (!bytes || bytes.byteLength === 0) return '';
  if (typeof Buffer !== 'undefined') {
    return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('base64');
  }
  let bin = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin);
}

/**
 * Decodes a Base64 string to a `Uint8Array`.
 */
export function base64ToBytes(b64) {
  if (!b64) return new Uint8Array(0);
  if (typeof Buffer !== 'undefined') {
    const buf = Buffer.from(b64, 'base64');
    return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  }
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

/**
 * Parses an RFC 1740 AppleDouble v1/v2 (`._<name>`) binary buffer into its
 * `finderInfo` (Entry ID 9) and `resourceFork` (Entry ID 2) byte slices.
 * Matches `Sources/ClassicMacFormats/AppleDouble.swift`.
 *
 * @param {Uint8Array} bytes
 * @returns {{ finderInfo: Uint8Array | null, resourceFork: Uint8Array | null } | null}
 */
export function parseAppleDouble(bytes) {
  if (!(bytes instanceof Uint8Array)) {
    bytes = bytes ? new Uint8Array(bytes) : new Uint8Array(0);
  }
  if (bytes.byteLength < 26) return null;

  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const magic = dv.getUint32(0, false);
  if (magic !== APPLEDOUBLE_MAGIC) return null;

  const version = dv.getUint32(4, false);
  if (version !== 0x00010000 && version !== APPLEDOUBLE_VERSION) return null;

  const numEntries = dv.getUint16(24, false);
  let finderInfo = null;
  let resourceFork = null;

  for (let i = 0; i < numEntries; i++) {
    const descOff = 26 + i * 12;
    if (descOff + 12 > bytes.byteLength) break;

    const entryId = dv.getUint32(descOff, false);
    const entryOffset = dv.getUint32(descOff + 4, false);
    const entryLength = dv.getUint32(descOff + 8, false);

    if (entryOffset > bytes.byteLength || entryLength > bytes.byteLength - entryOffset) {
      continue;
    }

    if (entryId === APPLEDOUBLE_ENTRY_FINDER_INFO) {
      finderInfo = bytes.slice(entryOffset, entryOffset + entryLength);
    } else if (entryId === APPLEDOUBLE_ENTRY_RESOURCE_FORK) {
      resourceFork = bytes.slice(entryOffset, entryOffset + entryLength);
    }
  }

  return { finderInfo, resourceFork };
}

/**
 * Builds an RFC 1740 / macOS AppleDouble v2 (`._<name>`) binary buffer from
 * optional `finderInfo` (padded to >= 32 bytes) and optional `resourceFork`.
 *
 * Entry descriptors are emitted in ascending ID order (2 before 9), while data
 * places FinderInfo first after the header followed by Resource Fork — matching
 * `Sources/ClassicMacFormats/AppleDouble.swift` byte-for-byte.
 *
 * @param {{ finderInfo?: Uint8Array | null, resourceFork?: Uint8Array | null }} opts
 * @returns {Uint8Array}
 */
export function buildAppleDouble({ finderInfo = null, resourceFork = null } = {}) {
  const fiSrc = finderInfo instanceof Uint8Array ? finderInfo : (finderInfo ? new Uint8Array(finderInfo) : null);
  const paddedFI = new Uint8Array(Math.max(32, fiSrc ? fiSrc.byteLength : 32));
  if (fiSrc && fiSrc.byteLength > 0) {
    paddedFI.set(fiSrc.subarray(0, paddedFI.byteLength), 0);
  }

  const rfSrc = resourceFork instanceof Uint8Array
    ? resourceFork
    : (resourceFork ? new Uint8Array(resourceFork) : null);
  const hasResourceFork = Boolean(rfSrc && rfSrc.byteLength > 0);
  const numEntries = hasResourceFork ? 2 : 1;

  const headerSize = 26 + numEntries * 12;
  const finderInfoOffset = headerSize;
  const resourceForkOffset = headerSize + paddedFI.byteLength;
  const totalSize = resourceForkOffset + (hasResourceFork ? rfSrc.byteLength : 0);

  const out = new Uint8Array(totalSize);
  const dv = new DataView(out.buffer);

  dv.setUint32(0, APPLEDOUBLE_MAGIC, false);
  dv.setUint32(4, APPLEDOUBLE_VERSION, false);
  out.set(APPLEDOUBLE_FILLER, 8);
  dv.setUint16(24, numEntries, false);

  let descOff = 26;
  if (hasResourceFork) {
    dv.setUint32(descOff, APPLEDOUBLE_ENTRY_RESOURCE_FORK, false);
    dv.setUint32(descOff + 4, resourceForkOffset, false);
    dv.setUint32(descOff + 8, rfSrc.byteLength, false);
    descOff += 12;
  }

  dv.setUint32(descOff, APPLEDOUBLE_ENTRY_FINDER_INFO, false);
  dv.setUint32(descOff + 4, finderInfoOffset, false);
  dv.setUint32(descOff + 8, paddedFI.byteLength, false);

  out.set(paddedFI, finderInfoOffset);
  if (hasResourceFork) {
    out.set(rfSrc, resourceForkOffset);
  }

  return out;
}

function normalizeFinderInfo32(bytes) {
  if (!bytes || bytes.byteLength === 0) return null;
  const out = new Uint8Array(32);
  out.set(bytes.subarray(0, 32), 0);
  return out;
}

function splitRelPath(relPath) {
  if (relPath == null || relPath === '') return [];
  const str = String(relPath);
  if (str.includes('\0')) {
    throw new FSAccessError('INVALID_PATH', 'Path contains NUL byte');
  }
  const parts = str.split('/').filter((p) => p.length > 0);
  for (const part of parts) {
    if (part === '.' || part === '..') {
      throw new FSAccessError('INVALID_PATH', `Invalid path component: ${part}`);
    }
  }
  return parts;
}

function mapDomError(err) {
  if (err instanceof FSAccessError) return err;
  const name = err?.name || '';
  if (name === 'NotFoundError') return new FSAccessError('NOT_FOUND', err.message);
  if (name === 'NotAllowedError' || name === 'SecurityError') return new FSAccessError('NOT_ALLOWED', err.message);
  if (name === 'TypeMismatchError') return new FSAccessError('TYPE_MISMATCH', err.message);
  if (name === 'InvalidModificationError') return new FSAccessError('DIR_NOT_EMPTY', err.message);
  if (name === 'AbortError') return new FSAccessError('CANCELLED', err.message);
  return new FSAccessError('MISC', String(err?.message || err));
}

async function readFileHandleBytes(fileHandle) {
  const file = await fileHandle.getFile();
  const ab = await file.arrayBuffer();
  return new Uint8Array(ab);
}

async function writeFileHandleFull(fileHandle, bytes) {
  const writable = await fileHandle.createWritable({ keepExistingData: false });
  try {
    if (bytes.byteLength > 0) {
      await writable.write(bytes);
    }
    await writable.close();
  } catch (err) {
    try { await writable.abort?.(); } catch {}
    throw err;
  }
}

async function tryGetChildEntry(dirHandle, name) {
  try {
    const fileHandle = await dirHandle.getFileHandle(name, { create: false });
    return { kind: 'file', handle: fileHandle };
  } catch (err) {
    if (err?.name === 'TypeMismatchError') {
      const subDir = await dirHandle.getDirectoryHandle(name, { create: false });
      return { kind: 'directory', handle: subDir };
    }
    if (err?.name === 'NotFoundError') {
      return null;
    }
    throw err;
  }
}

async function readSidecarMetadata(parentDir, baseName) {
  try {
    const scHandle = await parentDir.getFileHandle(sidecarNameFor(baseName), { create: false });
    const bytes = await readFileHandleBytes(scHandle);
    const parsed = parseAppleDouble(bytes);
    if (!parsed) {
      return { resourceFork: null, finderInfo: null, resourceForkSize: 0 };
    }
    const rf = parsed.resourceFork || null;
    const fi = normalizeFinderInfo32(parsed.finderInfo);
    return {
      resourceFork: rf,
      finderInfo: fi,
      resourceForkSize: rf ? rf.byteLength : 0,
    };
  } catch (err) {
    if (err?.name === 'NotFoundError' || err?.name === 'TypeMismatchError') {
      return { resourceFork: null, finderInfo: null, resourceForkSize: 0 };
    }
    throw err;
  }
}

async function removeSidecarIfPresent(parentDir, baseName) {
  try {
    await parentDir.removeEntry(sidecarNameFor(baseName), { recursive: false });
  } catch (err) {
    if (err?.name !== 'NotFoundError') {
      // Ignore non-fatal sidecar cleanup failures
    }
  }
}

/**
 * Name for a temporary copy that a rename makes in the user's folder. It must not begin with `._`,
 * which would make a copy left behind look like an AppleDouble sidecar and stay hidden.
 */
function renameTempName() {
  return `.aftertalk_rename_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`;
}

/**
 * Renames a file so that only the case of its name changes. On a case-insensitive disk both
 * names are the same file, so the old one must go before the new one is written. `data` is on
 * disk under a temporary name meanwhile, and stays there if a step fails.
 */
async function renameFileCaseOnly(dirHandle, fromName, toName, data) {
  const tempName = renameTempName();
  await writeFileHandleFull(await dirHandle.getFileHandle(tempName, { create: true }), data);
  await dirHandle.removeEntry(fromName, { recursive: false });
  await writeFileHandleFull(await dirHandle.getFileHandle(toName, { create: true }), data);
  await dirHandle.removeEntry(tempName, { recursive: false });
}

async function copyDirectoryRecursive(srcDir, dstDir) {
  for await (const [name, entry] of srcDir.entries()) {
    if (entry.kind === 'directory') {
      const subDst = await dstDir.getDirectoryHandle(name, { create: true });
      await copyDirectoryRecursive(entry, subDst);
    } else {
      const data = await readFileHandleBytes(entry);
      const dstFile = await dstDir.getFileHandle(name, { create: true });
      await writeFileHandleFull(dstFile, data);
    }
  }
}

/**
 * Browser File System Access API bridge managing picked `FileSystemDirectoryHandle`
 * instances and serving async filesystem + AppleDouble sidecar operations for WASI.
 */
export class FileSystemAccessBridge {
  /**
   * @param {{ showDirectoryPicker?: Function, windowObj?: any }} [options]
   */
  constructor({ showDirectoryPicker = null, windowObj = typeof window !== 'undefined' ? window : undefined } = {}) {
    this._customPicker = typeof showDirectoryPicker === 'function' ? showDirectoryPicker : null;
    this._windowObj = windowObj;
    this._nextId = 1;
    /** @type {Map<string, { handleId: string, handle: any, name: string, readOnly: boolean, mtime: number }>} */
    this._handles = new Map();
  }

  /**
   * Dynamically evaluates whether `showDirectoryPicker` is available (supporting both
   * real Chromium browsers and runtime-injected mocks in automated E2E tests).
   */
  get supported() {
    return Boolean(this._customPicker || isFileSystemAccessSupported(this._windowObj));
  }

  /**
   * Registers an already-obtained `FileSystemDirectoryHandle` under an opaque
   * `fsa://<id>/<dirName>` handle ID.
   */
  registerDirectoryHandle(dirHandle, { readOnly = false } = {}) {
    if (!dirHandle || dirHandle.kind !== 'directory') {
      throw new FSAccessError('TYPE_MISMATCH', 'Expected a FileSystemDirectoryHandle');
    }
    const id = this._nextId++;
    const name = dirHandle.name || `Shared ${id}`;
    const handleId = `fsa://${id}/${name}`;
    const record = {
      handleId,
      handle: dirHandle,
      name,
      readOnly: Boolean(readOnly),
      mtime: Date.now(),
    };
    this._handles.set(handleId, record);
    return { handleId, name, readOnly: record.readOnly };
  }

  unregisterHandle(handleId) {
    return this._handles.delete(handleId);
  }

  hasHandle(handleId) {
    return this._handles.has(handleId);
  }

  listHandles() {
    return Array.from(this._handles.values()).map(({ handleId, name, readOnly }) => ({
      handleId,
      name,
      readOnly,
    }));
  }

  /**
   * Opens the browser's directory picker (`window.showDirectoryPicker`) and registers
   * the selected directory handle. Returns `null` if the user cancels (`AbortError`).
   */
  async pickSharedDirectory({ readOnly = false } = {}) {
    const picker = this._customPicker || (this._windowObj && this._windowObj.showDirectoryPicker);
    if (typeof picker !== 'function') {
      throw new FSAccessError(
        'UNSUPPORTED',
        'File System Access API (showDirectoryPicker) is not supported in this browser.',
      );
    }
    try {
      const mode = readOnly ? 'read' : 'readwrite';
      const dirHandle = await picker.call(this._windowObj, { mode });
      if (!dirHandle) return null;
      return this.registerDirectoryHandle(dirHandle, { readOnly });
    } catch (err) {
      if (err?.name === 'AbortError') return null;
      throw mapDomError(err);
    }
  }

  _requireRecord(handleId, { writable = false } = {}) {
    const record = this._handles.get(handleId);
    if (!record) {
      throw new FSAccessError('NOT_FOUND', `Unknown directory handle: ${handleId}`);
    }
    if (writable && record.readOnly) {
      throw new FSAccessError('READ_ONLY', 'Directory handle is read-only');
    }
    return record;
  }

  async _resolveDir(rootHandle, parts) {
    let dir = rootHandle;
    for (const part of parts) {
      try {
        dir = await dir.getDirectoryHandle(part, { create: false });
      } catch (err) {
        throw mapDomError(err);
      }
    }
    return dir;
  }

  async _resolveParentAndLeaf(rootHandle, relPath) {
    const parts = splitRelPath(relPath);
    if (parts.length === 0) {
      throw new FSAccessError('INVALID_PATH', 'Path must not be empty');
    }
    const leaf = parts[parts.length - 1];
    const parent = await this._resolveDir(rootHandle, parts.slice(0, -1));
    return { parent, leaf, parts };
  }

  /**
   * Enumerates visible directory entries at `relPath`, hiding names that start with a
   * period, and AppleDouble `._*` sidecars while attaching their parsed `resourceForkSize` and `finderInfo`.
   */
  async listDir(handleId, relPath = '') {
    const record = this._requireRecord(handleId);
    const parts = splitRelPath(relPath);
    const dir = await this._resolveDir(record.handle, parts);

    const visible = [];
    const sidecars = new Map();

    try {
      for await (const [name, handle] of dir.entries()) {
        if (isAppleDoubleName(name)) {
          if (handle.kind === 'file') {
            sidecars.set(name.slice(2), handle);
          }
          continue;
        }
        if (isHiddenName(name)) continue;
        visible.push({ name, handle });
      }
    } catch (err) {
      throw mapDomError(err);
    }

    const entries = [];
    for (const { name, handle } of visible) {
      const isDirectory = handle.kind === 'directory';
      let size = 0;
      let mtime = record.mtime;
      let offspringCount = 0;

      if (!isDirectory) {
        try {
          const file = await handle.getFile();
          size = Number(file.size || 0);
          mtime = Number(file.lastModified || record.mtime);
        } catch (err) {
          // Deleted since the folder was read. A file that can't be read, such as a locked one, stays in
          // the list as an empty file.
          if (mapDomError(err).code === 'NOT_FOUND') continue;
        }
      } else {
        try {
          for await (const [childName] of handle.entries()) {
            if (!isHiddenName(childName)) {
              offspringCount++;
            }
          }
        } catch {
          offspringCount = 0;
        }
      }

      let resourceForkSize = 0;
      let finderInfo = null;
      const scHandle = sidecars.get(name);
      if (scHandle) {
        try {
          const scBytes = await readFileHandleBytes(scHandle);
          const parsed = parseAppleDouble(scBytes);
          if (parsed) {
            resourceForkSize = parsed.resourceFork ? parsed.resourceFork.byteLength : 0;
            finderInfo = normalizeFinderInfo32(parsed.finderInfo);
          }
        } catch {
          // Corrupt or unreadable sidecar falls back cleanly to zero metadata
        }
      }

      entries.push({
        name,
        isDirectory,
        size,
        mtime,
        offspringCount,
        resourceForkSize,
        finderInfo,
      });
    }

    entries.sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: 'base' }));
    return entries;
  }

  /**
   * Returns metadata for `relPath` (or the volume root when `relPath === ''`),
   * including sibling AppleDouble `resourceForkSize` and 32-byte `finderInfo`.
   */
  async stat(handleId, relPath = '') {
    const record = this._requireRecord(handleId);
    const parts = splitRelPath(relPath);
    if (parts.length === 0) {
      let offspringCount = 0;
      try {
        for await (const [childName] of record.handle.entries()) {
          if (!isHiddenName(childName)) {
            offspringCount++;
          }
        }
      } catch (err) {
        throw mapDomError(err);
      }
      return {
        name: record.name,
        isDirectory: true,
        size: 0,
        mtime: record.mtime,
        offspringCount,
        resourceForkSize: 0,
        finderInfo: null,
      };
    }

    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    let entry;
    try {
      entry = await tryGetChildEntry(parent, leaf);
    } catch (err) {
      throw mapDomError(err);
    }
    if (!entry) {
      throw new FSAccessError('NOT_FOUND', `Not found: ${relPath}`);
    }

    let size = 0;
    let mtime = record.mtime;
    let offspringCount = 0;

    if (entry.kind === 'file') {
      try {
        const file = await entry.handle.getFile();
        size = Number(file.size || 0);
        mtime = Number(file.lastModified || record.mtime);
      } catch (err) {
        throw mapDomError(err);
      }
    } else {
      try {
        for await (const [childName] of entry.handle.entries()) {
          if (!isHiddenName(childName)) {
            offspringCount++;
          }
        }
      } catch {
        offspringCount = 0;
      }
    }

    const sc = await readSidecarMetadata(parent, leaf);
    return {
      name: leaf,
      isDirectory: entry.kind === 'directory',
      size,
      mtime,
      offspringCount,
      resourceForkSize: sc.resourceForkSize,
      finderInfo: sc.finderInfo,
    };
  }

  /**
   * Reads up to `length` bytes from the data fork of `relPath` starting at `offset`.
   */
  async readFile(handleId, relPath, offset = 0, length = 0) {
    const record = this._requireRecord(handleId);
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    let fh;
    try {
      fh = await parent.getFileHandle(leaf, { create: false });
    } catch (err) {
      throw mapDomError(err);
    }
    try {
      const file = await fh.getFile();
      const start = Math.max(0, Number(offset) || 0);
      const reqLen = Math.max(0, Number(length) || 0);
      if (start >= file.size || reqLen === 0) {
        return { data: new Uint8Array(0), eof: start >= file.size, fileSize: file.size };
      }
      const end = Math.min(file.size, start + reqLen);
      const ab = await file.slice(start, end).arrayBuffer();
      return {
        data: new Uint8Array(ab),
        eof: end >= file.size,
        fileSize: file.size,
      };
    } catch (err) {
      throw mapDomError(err);
    }
  }

  /**
   * Writes `bytes` into the data fork of `relPath` at `offset`, optionally truncating
   * (or zero-extending) the file to `offset + bytes.byteLength` when `truncate === true`.
   */
  async writeFile(handleId, relPath, offset = 0, bytes = new Uint8Array(0), truncate = false) {
    const record = this._requireRecord(handleId, { writable: true });
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const payload = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || 0);
    const pos = Math.max(0, Number(offset) || 0);

    let fh;
    try {
      fh = await parent.getFileHandle(leaf, { create: false });
    } catch (err) {
      throw mapDomError(err);
    }

    try {
      const existing = await fh.getFile();
      const currentSize = Number(existing.size || 0);
      const keepExistingData = !(truncate && pos === 0);
      const writable = await fh.createWritable({ keepExistingData });
      try {
        if (keepExistingData && pos > currentSize) {
          await writable.write({
            type: 'write',
            position: currentSize,
            data: new Uint8Array(pos - currentSize),
          });
        } else if (!keepExistingData && pos > 0) {
          await writable.write({
            type: 'write',
            position: 0,
            data: new Uint8Array(pos),
          });
        }
        if (payload.byteLength > 0) {
          await writable.write({
            type: 'write',
            position: pos,
            data: payload,
          });
        }
        if (truncate) {
          await writable.truncate(pos + payload.byteLength);
        }
        await writable.close();
      } catch (innerErr) {
        try { await writable.abort?.(); } catch {}
        throw innerErr;
      }
      const newSize = truncate
        ? pos + payload.byteLength
        : Math.max(currentSize, pos + payload.byteLength);
      return { newSize };
    } catch (err) {
      throw mapDomError(err);
    }
  }

  /**
   * Reads up to `length` bytes from the Classic Mac resource fork stored inside
   * `relPath`'s AppleDouble `._<leaf>` sidecar (Entry ID 2).
   */
  async readResourceFork(handleId, relPath, offset = 0, length = 0) {
    const record = this._requireRecord(handleId);
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const entry = await tryGetChildEntry(parent, leaf).catch((e) => { throw mapDomError(e); });
    if (!entry) throw new FSAccessError('NOT_FOUND', `Not found: ${relPath}`);
    if (entry.kind !== 'file') throw new FSAccessError('TYPE_MISMATCH', 'Not a file');

    const sc = await readSidecarMetadata(parent, leaf);
    const rf = sc.resourceFork || new Uint8Array(0);
    const start = Math.max(0, Number(offset) || 0);
    const reqLen = Math.max(0, Number(length) || 0);
    if (start >= rf.byteLength || reqLen === 0) {
      return { data: new Uint8Array(0), eof: start >= rf.byteLength, forkSize: rf.byteLength };
    }
    const end = Math.min(rf.byteLength, start + reqLen);
    return {
      data: rf.slice(start, end),
      eof: end >= rf.byteLength,
      forkSize: rf.byteLength,
    };
  }

  /**
   * Writes/truncates the Classic Mac resource fork stored inside `relPath`'s
   * AppleDouble `._<leaf>` sidecar (Entry ID 2), preserving any existing 32-byte
   * FinderInfo (Entry ID 9).
   */
  async writeResourceFork(handleId, relPath, offset = 0, bytes = new Uint8Array(0), truncate = false) {
    const record = this._requireRecord(handleId, { writable: true });
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const entry = await tryGetChildEntry(parent, leaf).catch((e) => { throw mapDomError(e); });
    if (!entry) throw new FSAccessError('NOT_FOUND', `Not found: ${relPath}`);
    if (entry.kind !== 'file') throw new FSAccessError('TYPE_MISMATCH', 'Not a file');

    const payload = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || 0);
    const pos = Math.max(0, Number(offset) || 0);

    const existing = await readSidecarMetadata(parent, leaf);
    const oldRF = existing.resourceFork || new Uint8Array(0);
    const newLen = truncate
      ? pos + payload.byteLength
      : Math.max(oldRF.byteLength, pos + payload.byteLength);

    const updatedRF = new Uint8Array(newLen);
    if (oldRF.byteLength > 0) {
      updatedRF.set(oldRF.subarray(0, Math.min(oldRF.byteLength, newLen)), 0);
    }
    if (payload.byteLength > 0) {
      updatedRF.set(payload, pos);
    }

    const adBytes = buildAppleDouble({
      finderInfo: existing.finderInfo,
      resourceFork: updatedRF.byteLength > 0 ? updatedRF : null,
    });
    try {
      const scHandle = await parent.getFileHandle(sidecarNameFor(leaf), { create: true });
      await writeFileHandleFull(scHandle, adBytes);
    } catch (err) {
      throw mapDomError(err);
    }
    return { newSize: updatedRF.byteLength };
  }

  /**
   * Persists 32-byte Classic Mac FinderInfo (`FInfo`+`FXInfo` or `DInfo`+`DXInfo`)
   * into `relPath`'s AppleDouble `._<leaf>` sidecar (Entry ID 9), preserving any
   * existing resource fork (Entry ID 2).
   */
  async setFinderInfo(handleId, relPath, finderInfoBytes) {
    const record = this._requireRecord(handleId, { writable: true });
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const entry = await tryGetChildEntry(parent, leaf).catch((e) => { throw mapDomError(e); });
    if (!entry) throw new FSAccessError('NOT_FOUND', `Not found: ${relPath}`);

    const existing = await readSidecarMetadata(parent, leaf);
    const fi = normalizeFinderInfo32(
      finderInfoBytes instanceof Uint8Array ? finderInfoBytes : new Uint8Array(finderInfoBytes || 0),
    ) || new Uint8Array(32);

    const adBytes = buildAppleDouble({
      finderInfo: fi,
      resourceFork: existing.resourceFork,
    });
    try {
      const scHandle = await parent.getFileHandle(sidecarNameFor(leaf), { create: true });
      await writeFileHandleFull(scHandle, adBytes);
    } catch (err) {
      throw mapDomError(err);
    }
    return { ok: true };
  }

  /**
   * Creates a new empty file at `relPath`. Throws `EXISTS` if an entry already exists.
   */
  async createFile(handleId, relPath) {
    const record = this._requireRecord(handleId, { writable: true });
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const existing = await tryGetChildEntry(parent, leaf).catch((e) => { throw mapDomError(e); });
    if (existing) {
      throw new FSAccessError('EXISTS', `Already exists: ${relPath}`);
    }
    try {
      await parent.getFileHandle(leaf, { create: true });
    } catch (err) {
      throw mapDomError(err);
    }
    return { ok: true };
  }

  /**
   * Creates a new empty directory at `relPath`. Throws `EXISTS` if an entry already exists.
   */
  async createDir(handleId, relPath) {
    const record = this._requireRecord(handleId, { writable: true });
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const existing = await tryGetChildEntry(parent, leaf).catch((e) => { throw mapDomError(e); });
    if (existing) {
      throw new FSAccessError('EXISTS', `Already exists: ${relPath}`);
    }
    try {
      await parent.getDirectoryHandle(leaf, { create: true });
    } catch (err) {
      throw mapDomError(err);
    }
    return { ok: true };
  }

  /**
   * Deletes the file or empty directory at `relPath`, along with any sibling
   * `._<leaf>` AppleDouble sidecar. Rejects non-empty directories with `DIR_NOT_EMPTY`,
   * also when the contents are hidden, except for the macOS Finder's `.DS_Store`.
   */
  async deleteEntry(handleId, relPath) {
    const record = this._requireRecord(handleId, { writable: true });
    const { parent, leaf } = await this._resolveParentAndLeaf(record.handle, relPath);
    const entry = await tryGetChildEntry(parent, leaf).catch((e) => { throw mapDomError(e); });
    if (!entry) {
      throw new FSAccessError('NOT_FOUND', `Not found: ${relPath}`);
    }

    if (entry.kind === 'directory') {
      const leftovers = [];
      for await (const [childName, child] of entry.handle.entries()) {
        // A folder with such a name may hold anything.
        if (child.kind !== 'file' || (childName !== '.DS_Store' && !isAppleDoubleName(childName))) {
          throw new FSAccessError('DIR_NOT_EMPTY', `Directory not empty: ${relPath}`);
        }
        leftovers.push(childName);
      }
      try {
        for (const name of leftovers) await entry.handle.removeEntry(name);
        // Not recursive: something that was put in the folder since must survive.
        await parent.removeEntry(leaf, { recursive: false });
      } catch (err) {
        throw mapDomError(err);
      }
    } else {
      try {
        await parent.removeEntry(leaf, { recursive: false });
      } catch (err) {
        throw mapDomError(err);
      }
    }

    await removeSidecarIfPresent(parent, leaf);
    return { ok: true };
  }

  /**
   * Renames or moves `oldRelPath` to `newRelPath` (within the same shared directory
   * handle), automatically moving any sibling `._<leaf>` AppleDouble sidecar alongside.
   */
  async renameEntry(handleId, oldRelPath, newRelPath) {
    const record = this._requireRecord(handleId, { writable: true });
    const src = await this._resolveParentAndLeaf(record.handle, oldRelPath);
    const dst = await this._resolveParentAndLeaf(record.handle, newRelPath);

    const oldJoined = src.parts.join('/');
    const newJoined = dst.parts.join('/');
    if (oldJoined === newJoined) return { ok: true };
    if (newJoined.startsWith(`${oldJoined}/`)) {
      throw new FSAccessError('INVALID_PATH', 'Cannot move a directory into itself');
    }

    const srcEntry = await tryGetChildEntry(src.parent, src.leaf).catch((e) => { throw mapDomError(e); });
    if (!srcEntry) {
      throw new FSAccessError('NOT_FOUND', `Not found: ${oldRelPath}`);
    }

    const isCaseOnlySameParent =
      src.parts.slice(0, -1).join('/') === dst.parts.slice(0, -1).join('/') &&
      src.leaf.toLowerCase() === dst.leaf.toLowerCase();

    if (isCaseOnlySameParent) {
      // A disk that tells upper and lower case apart can hold both names, as two files. On other disks
      // asking for the new name finds the old file, so only the list of names can tell.
      const names = new Set();
      try {
        for await (const [name] of src.parent.entries()) names.add(name);
      } catch (e) {
        throw mapDomError(e);
      }
      if (names.has(src.leaf) && names.has(dst.leaf)) {
        throw new FSAccessError('EXISTS', `Destination already exists: ${newRelPath}`);
      }
    } else {
      const dstExisting = await tryGetChildEntry(dst.parent, dst.leaf).catch((e) => { throw mapDomError(e); });
      if (dstExisting) {
        throw new FSAccessError('EXISTS', `Destination already exists: ${newRelPath}`);
      }
    }

    // Snapshot optional sibling AppleDouble sidecar before moving
    let sidecarBytes = null;
    try {
      const scHandle = await src.parent.getFileHandle(sidecarNameFor(src.leaf), { create: false });
      sidecarBytes = await readFileHandleBytes(scHandle);
    } catch {
      sidecarBytes = null;
    }

    try {
      if (srcEntry.kind === 'file') {
        const data = await readFileHandleBytes(srcEntry.handle);
        if (isCaseOnlySameParent) {
          await renameFileCaseOnly(src.parent, src.leaf, dst.leaf, data);
        } else {
          const dstFile = await dst.parent.getFileHandle(dst.leaf, { create: true });
          await writeFileHandleFull(dstFile, data);
          await src.parent.removeEntry(src.leaf, { recursive: false });
        }
      } else {
        // Directory move/rename: copy tree recursively, then delete original.
        if (isCaseOnlySameParent) {
          const tempName = renameTempName();
          const tmpDir = await src.parent.getDirectoryHandle(tempName, { create: true });
          await copyDirectoryRecursive(srcEntry.handle, tmpDir);
          await src.parent.removeEntry(src.leaf, { recursive: true });
          const finalDir = await dst.parent.getDirectoryHandle(dst.leaf, { create: true });
          await copyDirectoryRecursive(tmpDir, finalDir);
          await src.parent.removeEntry(tempName, { recursive: true });
        } else {
          const dstDir = await dst.parent.getDirectoryHandle(dst.leaf, { create: true });
          await copyDirectoryRecursive(srcEntry.handle, dstDir);
          await src.parent.removeEntry(src.leaf, { recursive: true });
        }
      }

      if (sidecarBytes !== null) {
        if (isCaseOnlySameParent) {
          await renameFileCaseOnly(src.parent, sidecarNameFor(src.leaf), sidecarNameFor(dst.leaf), sidecarBytes);
        } else {
          const dstSC = await dst.parent.getFileHandle(sidecarNameFor(dst.leaf), { create: true });
          await writeFileHandleFull(dstSC, sidecarBytes);
          await removeSidecarIfPresent(src.parent, src.leaf);
        }
      }
    } catch (err) {
      throw mapDomError(err);
    }

    return { ok: true };
  }

  /**
   * Routes a WASI `wasi_fs_request` RPC call and returns `{ json, payload }`.
   */
  async dispatchWasmRequest(op, params = {}, payload = new Uint8Array(0)) {
    switch (op) {
      case 'pickDirectory': {
        const picked = await this.pickSharedDirectory({ readOnly: Boolean(params.readOnly) });
        if (!picked) return { json: { cancelled: true }, payload: new Uint8Array(0) };
        return {
          json: {
            cancelled: false,
            handleId: picked.handleId,
            name: picked.name,
            readOnly: picked.readOnly,
          },
          payload: new Uint8Array(0),
        };
      }
      case 'listDir': {
        const entries = await this.listDir(params.handleId, params.relPath || '');
        return {
          json: {
            entries: entries.map((e) => ({
              name: e.name,
              isDirectory: e.isDirectory,
              size: e.size,
              mtime: e.mtime,
              offspringCount: e.offspringCount,
              resourceForkSize: e.resourceForkSize,
              finderInfo: e.finderInfo ? bytesToBase64(e.finderInfo) : null,
            })),
          },
          payload: new Uint8Array(0),
        };
      }
      case 'stat': {
        const st = await this.stat(params.handleId, params.relPath || '');
        return {
          json: {
            name: st.name,
            isDirectory: st.isDirectory,
            size: st.size,
            mtime: st.mtime,
            offspringCount: st.offspringCount,
            resourceForkSize: st.resourceForkSize,
            finderInfo: st.finderInfo ? bytesToBase64(st.finderInfo) : null,
          },
          payload: new Uint8Array(0),
        };
      }
      case 'readFile': {
        const res = await this.readFile(params.handleId, params.relPath || '', params.offset || 0, params.length || 0);
        return {
          json: { eof: res.eof, fileSize: res.fileSize },
          payload: res.data,
        };
      }
      case 'writeFile': {
        const res = await this.writeFile(
          params.handleId,
          params.relPath || '',
          params.offset || 0,
          payload,
          Boolean(params.truncate),
        );
        return { json: { newSize: res.newSize }, payload: new Uint8Array(0) };
      }
      case 'readResourceFork': {
        const res = await this.readResourceFork(
          params.handleId,
          params.relPath || '',
          params.offset || 0,
          params.length || 0,
        );
        return {
          json: { eof: res.eof, forkSize: res.forkSize },
          payload: res.data,
        };
      }
      case 'writeResourceFork': {
        const res = await this.writeResourceFork(
          params.handleId,
          params.relPath || '',
          params.offset || 0,
          payload,
          Boolean(params.truncate),
        );
        return { json: { newSize: res.newSize }, payload: new Uint8Array(0) };
      }
      case 'setFinderInfo': {
        await this.setFinderInfo(params.handleId, params.relPath || '', payload);
        return { json: { ok: true }, payload: new Uint8Array(0) };
      }
      case 'createFile': {
        await this.createFile(params.handleId, params.relPath || '');
        return { json: { ok: true }, payload: new Uint8Array(0) };
      }
      case 'createDir': {
        await this.createDir(params.handleId, params.relPath || '');
        return { json: { ok: true }, payload: new Uint8Array(0) };
      }
      case 'deleteEntry': {
        await this.deleteEntry(params.handleId, params.relPath || '');
        return { json: { ok: true }, payload: new Uint8Array(0) };
      }
      case 'renameEntry': {
        await this.renameEntry(params.handleId, params.oldRelPath || '', params.newRelPath || '');
        return { json: { ok: true }, payload: new Uint8Array(0) };
      }
      default:
        throw new FSAccessError('INVALID_OP', `Unknown fs-access op: ${op}`);
    }
  }
}

// MARK: - Virtual In-Memory FileSystemDirectoryHandle (Unit & E2E Testing)

function makeDOMError(name, message) {
  const err = new Error(message || name);
  err.name = name;
  return err;
}

class VirtualFileHandle {
  constructor(name, initialData = new Uint8Array(0), mtime = Date.now()) {
    this.kind = 'file';
    this.name = name;
    this._bytes = initialData instanceof Uint8Array
      ? initialData.slice()
      : (typeof initialData === 'string' ? textEncoder.encode(initialData) : new Uint8Array(initialData));
    this._mtime = mtime;
  }

  async getFile() {
    const snapshot = this._bytes.slice();
    const lastModified = this._mtime;
    const name = this.name;
    return {
      name,
      size: snapshot.byteLength,
      lastModified,
      async arrayBuffer() {
        return snapshot.buffer.slice(snapshot.byteOffset, snapshot.byteOffset + snapshot.byteLength);
      },
      async text() {
        return textDecoder.decode(snapshot);
      },
      slice(start = 0, end = snapshot.byteLength) {
        const sub = snapshot.slice(start, end);
        return {
          size: sub.byteLength,
          async arrayBuffer() {
            return sub.buffer.slice(sub.byteOffset, sub.byteOffset + sub.byteLength);
          },
        };
      },
    };
  }

  async createWritable({ keepExistingData = false } = {}) {
    let buf = keepExistingData ? this._bytes.slice() : new Uint8Array(0);
    let cursor = 0;
    let closed = false;
    const self = this;

    const ensureSize = (size) => {
      if (size <= buf.byteLength) return;
      const next = new Uint8Array(size);
      next.set(buf, 0);
      buf = next;
    };

    return {
      async write(chunk) {
        if (closed) throw makeDOMError('InvalidStateError', 'Writable stream is closed');
        if (chunk && typeof chunk === 'object' && !(chunk instanceof Uint8Array) && !(chunk instanceof ArrayBuffer) && typeof chunk.type === 'string') {
          if (chunk.type === 'seek') {
            cursor = Math.max(0, Number(chunk.position) || 0);
            return;
          }
          if (chunk.type === 'truncate') {
            const target = Math.max(0, Number(chunk.size) || 0);
            if (target < buf.byteLength) {
              buf = buf.slice(0, target);
            } else if (target > buf.byteLength) {
              ensureSize(target);
            }
            if (cursor > target) cursor = target;
            return;
          }
          if (chunk.type === 'write') {
            if (typeof chunk.position === 'number') cursor = Math.max(0, chunk.position);
            const raw = chunk.data;
            const bytes = raw instanceof Uint8Array
              ? raw
              : raw instanceof ArrayBuffer
                ? new Uint8Array(raw)
                : typeof raw === 'string'
                  ? textEncoder.encode(raw)
                  : new Uint8Array(raw || 0);
            ensureSize(cursor + bytes.byteLength);
            buf.set(bytes, cursor);
            cursor += bytes.byteLength;
            return;
          }
        }
        const bytes = chunk instanceof Uint8Array
          ? chunk
          : chunk instanceof ArrayBuffer
            ? new Uint8Array(chunk)
            : typeof chunk === 'string'
              ? textEncoder.encode(chunk)
              : new Uint8Array(chunk || 0);
        ensureSize(cursor + bytes.byteLength);
        buf.set(bytes, cursor);
        cursor += bytes.byteLength;
      },
      async truncate(size) {
        if (closed) throw makeDOMError('InvalidStateError', 'Writable stream is closed');
        const target = Math.max(0, Number(size) || 0);
        if (target < buf.byteLength) {
          buf = buf.slice(0, target);
        } else if (target > buf.byteLength) {
          ensureSize(target);
        }
        if (cursor > target) cursor = target;
      },
      async close() {
        if (closed) return;
        closed = true;
        self._bytes = buf;
        self._mtime = Date.now();
      },
      async abort() {
        closed = true;
      },
    };
  }
}

class VirtualDirectoryHandle {
  constructor(name, initialTree = {}) {
    this.kind = 'directory';
    this.name = name;
    /** @type {Map<string, VirtualDirectoryHandle | VirtualFileHandle>} */
    this._entries = new Map();
    for (const [entryName, spec] of Object.entries(initialTree || {})) {
      if (
        spec &&
        typeof spec === 'object' &&
        !(spec instanceof Uint8Array) &&
        !(spec instanceof ArrayBuffer) &&
        !Object.prototype.hasOwnProperty.call(spec, 'data')
      ) {
        this._entries.set(entryName, new VirtualDirectoryHandle(entryName, spec));
      } else if (spec && typeof spec === 'object' && Object.prototype.hasOwnProperty.call(spec, 'data')) {
        this._entries.set(entryName, new VirtualFileHandle(entryName, spec.data, spec.mtime ?? Date.now()));
      } else {
        this._entries.set(entryName, new VirtualFileHandle(entryName, spec));
      }
    }
  }

  async *entries() {
    for (const pair of this._entries.entries()) {
      yield pair;
    }
  }

  async *keys() {
    for (const k of this._entries.keys()) yield k;
  }

  async *values() {
    for (const v of this._entries.values()) yield v;
  }

  [Symbol.asyncIterator]() {
    return this.entries();
  }

  async getDirectoryHandle(name, { create = false } = {}) {
    const existing = this._entries.get(name);
    if (existing) {
      if (existing.kind !== 'directory') {
        throw makeDOMError('TypeMismatchError', `${name} is a file, not a directory`);
      }
      return existing;
    }
    if (!create) {
      throw makeDOMError('NotFoundError', `Directory not found: ${name}`);
    }
    const created = new VirtualDirectoryHandle(name, {});
    this._entries.set(name, created);
    return created;
  }

  async getFileHandle(name, { create = false } = {}) {
    const existing = this._entries.get(name);
    if (existing) {
      if (existing.kind !== 'file') {
        throw makeDOMError('TypeMismatchError', `${name} is a directory, not a file`);
      }
      return existing;
    }
    if (!create) {
      throw makeDOMError('NotFoundError', `File not found: ${name}`);
    }
    const created = new VirtualFileHandle(name, new Uint8Array(0));
    this._entries.set(name, created);
    return created;
  }

  async removeEntry(name, { recursive = false } = {}) {
    const existing = this._entries.get(name);
    if (!existing) {
      throw makeDOMError('NotFoundError', `Entry not found: ${name}`);
    }
    if (existing.kind === 'directory' && existing._entries.size > 0 && !recursive) {
      throw makeDOMError('InvalidModificationError', `Directory not empty: ${name}`);
    }
    this._entries.delete(name);
  }
}

/**
 * Creates a WHATWG File System Access API-compatible in-memory
 * `FileSystemDirectoryHandle` populated from `initialTree` for Node unit tests
 * and headless Chromium E2E testing.
 *
 * @param {string} name
 * @param {Record<string, any>} [initialTree]
 */
export function createVirtualDirectoryHandle(name, initialTree = {}) {
  return new VirtualDirectoryHandle(name, initialTree);
}
