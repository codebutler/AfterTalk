// file-drop.js
// Reads files that were dropped on the page.

/**
 * Hands over the dropped files one after the other. Browsers list a folder as a file that can't be
 * read. It is left out, and the files after it still arrive.
 *
 * @param {Iterable<File>} files
 * @param {(name: string, bytes: Uint8Array) => void} deliver
 * @returns {Promise<string[]>} Names of the items that could not be read
 */
export async function readDroppedFiles(files, deliver) {
  const skipped = [];
  for (const file of files) {
    let bytes;
    try {
      bytes = new Uint8Array(await file.arrayBuffer());
    } catch {
      skipped.push(file.name);
      continue;
    }
    deliver(file.name, bytes);
  }
  return skipped;
}

/** Title and text of the message about items that `readDroppedFiles()` left out. */
export function describeSkippedFiles(names) {
  return {
    title: names.length === 1 ? `“${names[0]}” was not added` : `${names.length} items were not added`,
    body: `${names.length === 1 ? '' : `These items could not be read: ${names.join(', ')}. `
    }A web page can’t take a whole folder this way. Open the folder and drop the files in it instead.`,
  };
}
