// file-drop.js
// Reads files that were dropped on the page or picked in the browser's file dialog.

import { WasmMemoryFullError } from './wasm-memory.js';

/**
 * @typedef {{ name: string, isTooLarge: boolean }} SkippedFile A file that did not reach the app
 */

/**
 * Hands over files, all in one go: the app takes the files of one drop together only when no frame is
 * drawn between them. Browsers list a folder as a file that can't be read. It is left out, and the
 * other files still arrive.
 *
 * @param {Iterable<File>} files
 * @param {(name: string, bytes: Uint8Array) => void} deliver Throws `WasmMemoryFullError` when there is no room
 * @returns {Promise<SkippedFile[]>}
 */
export async function readFiles(files, deliver) {
  const skipped = [];
  const contents = [];
  for (const file of files) {
    try {
      contents.push({ name: file.name || 'file.bin', bytes: new Uint8Array(await file.arrayBuffer()) });
    } catch {
      skipped.push({ name: file.name, isTooLarge: false });
    }
  }
  for (const { name, bytes } of contents) {
    try {
      deliver(name, bytes);
    } catch (err) {
      if (!(err instanceof WasmMemoryFullError)) throw err;
      skipped.push({ name, isTooLarge: true });
    }
  }
  return skipped;
}

/**
 * Title and text of the message about files that `readFiles()` left out.
 *
 * @param {SkippedFile[]} skipped
 * @param {{ wereDropped: boolean }} options Only a drop can have a folder in it
 */
export function describeSkippedFiles(skipped, { wereDropped }) {
  const names = (isTooLarge) => skipped.filter((file) => file.isTooLarge === isTooLarge).map((file) => file.name);
  const isOnlyOne = skipped.length === 1;
  const unreadable = names(false);
  const tooLarge = names(true);
  const sentences = [];
  if (unreadable.length > 0) {
    if (!isOnlyOne) sentences.push(`These items could not be read: ${unreadable.join(', ')}.`);
    sentences.push(wereDropped
      ? 'A web page can’t take a whole folder this way. Open the folder and drop the files in it instead.'
      : 'The browser could not read from the disk. Check that you still have the file and may open it.');
  }
  if (tooLarge.length > 0) {
    sentences.push(isOnlyOne
      ? 'The file is too large for the memory of this page.'
      : `Too large for the memory of this page: ${tooLarge.join(', ')}.`);
  }
  return {
    title: isOnlyOne ? `“${skipped[0].name}” was not added` : `${skipped.length} items were not added`,
    body: sentences.join(' '),
  };
}

/**
 * Opens the browser's file dialog and hands over what is picked.
 *
 * @param {object} options
 * @param {boolean} options.multiple
 * @param {(name: string, bytes: Uint8Array) => void} options.deliver
 * @param {() => void} options.onDone Called once, also when nothing was picked
 * @param {(skipped: SkippedFile[]) => void} options.onSkipped Called when a file did not arrive
 */
export function pickFiles({ multiple, deliver, onDone, onSkipped }) {
  const input = document.createElement('input');
  input.type = 'file';
  input.multiple = multiple;
  input.style.cssText = 'position: fixed; left: -9999px; top: -9999px; opacity: 0; pointer-events: none';
  document.body.appendChild(input);

  let isSettled = false;
  const finish = async (files) => {
    if (isSettled) return;
    isSettled = true;
    input.remove();
    const skipped = await readFiles(files, deliver);
    onDone();
    if (skipped.length > 0) onSkipped(skipped);
  };
  input.addEventListener('change', () => { void finish(Array.from(input.files || [])); });
  input.addEventListener('cancel', () => { void finish([]); });
  try {
    input.click();
  } catch (err) {
    console.warn('[AfterTalk] Browser file picker error:', err);
    void finish([]);
  }
}
