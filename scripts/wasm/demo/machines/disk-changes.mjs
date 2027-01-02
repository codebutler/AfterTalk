// machines/disk-changes.mjs
// Adds our own programs to the disk of a demo Mac while it loads. The disk images on the asset host stay as
// they are: scripts/wasm/preinstall_chat.py makes these files when the website is built.
//
// A file is gzip. Inside are one line of JSON and then the new bytes of all its ranges, one after the other:
//   { "diskBytes": size of the disk, "before": SHA-256 of what the ranges held, "ranges": [[offset, length], ...] }

/** Reads a file with changes. Without one, or when it can't be read, the Mac starts with the plain disk. */
export async function fetchDiskChanges(url) {
  if (!url) return null;
  try {
    const res = await fetch(url);
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const unpacked = res.body.pipeThrough(new DecompressionStream('gzip'));
    return new Uint8Array(await new Response(unpacked).arrayBuffer());
  } catch (err) {
    console.warn(`[demo] No programs are added to this Mac's disk (${url}):`, err);
    return null;
  }
}

/**
 * Writes the changes into the disk. They only fit the disk that they were made from, so nothing is written
 * unless the ranges hold what they held then.
 *
 * @param {Uint8Array} disk
 * @param {Uint8Array|null} changes What `fetchDiskChanges` returned
 * @returns {Promise<boolean>} Whether the disk was changed
 */
export async function applyDiskChanges(disk, changes) {
  if (!changes) return false;
  const end = changes.indexOf(0x0a);
  const { diskBytes, before, ranges } = JSON.parse(new TextDecoder().decode(changes.subarray(0, end)));
  const size = ranges.reduce((sum, [, length]) => sum + length, 0);
  let fits = disk.byteLength === diskBytes && changes.byteLength === end + 1 + size
    && ranges.every(([offset, length]) => offset >= 0 && length >= 0 && offset + length <= diskBytes);
  if (fits) {
    const held = new Uint8Array(size);
    let at = 0;
    for (const [offset, length] of ranges) {
      held.set(disk.subarray(offset, offset + length), at);
      at += length;
    }
    const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', held));
    fits = Array.from(digest, (byte) => byte.toString(16).padStart(2, '0')).join('') === before;
  }
  if (!fits) {
    console.warn('[demo] The programs for this Mac were made for another disk, so they are left out.');
    return false;
  }
  let at = end + 1;
  for (const [offset, length] of ranges) {
    disk.set(changes.subarray(at, at + length), offset);
    at += length;
  }
  return true;
}
