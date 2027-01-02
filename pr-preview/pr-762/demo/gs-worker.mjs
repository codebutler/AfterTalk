// gs-worker.mjs
// Dedicated Web Worker that lazy-loads Ghostscript WASM (@okathira/ghostpdl-wasm,
// AGPL-3.0-or-later) from Cloudflare R2 ONLY when a PostScript print job arrives,
// compiles the WASM module once, and converts Classic Mac LaserWriter 8 PostScript
// jobs into verified %PDF- documents in isolated per-job Emscripten instances.

import { loadProgram } from './verified-program.mjs';

let ghostscript = null;

/** Loads Ghostscript once, from `gsBaseUrl` or else from `fallbackGsBaseUrl`. */
async function ensureGhostscriptLoaded(gsBaseUrl, fallbackGsBaseUrl, jobID) {
  if (!ghostscript) {
    self.postMessage({
      type: 'progress',
      jobID,
      message: 'Loading Ghostscript WASM (first print job)...',
    });
    ghostscript = (async () => {
      const addresses = [gsBaseUrl, fallbackGsBaseUrl].filter(Boolean)
        .map((base) => new URL(`${base.replace(/\/$/, '')}/gs.js`, self.location.href).href);
      let firstError;
      for (const address of new Set(addresses)) {
        try {
          return await loadProgram(address);
        } catch (err) {
          firstError ??= err;
        }
      }
      throw firstError;
    })();
  }
  try {
    return await ghostscript;
  } catch (err) {
    ghostscript = null; // The next job tries again.
    throw err;
  }
}

/**
 * Strips leading/trailing ASCII EOT (Ctrl-D, 0x04) framing bytes that Classic Mac
 * LaserWriter PostScript drivers occasionally emit around PAP print jobs.
 */
function stripPostScriptEOT(bytes) {
  let start = 0;
  let end = bytes.byteLength;
  while (start < end && (bytes[start] === 0x04 || bytes[start] === 0x00)) start++;
  while (end > start && (bytes[end - 1] === 0x04 || bytes[end - 1] === 0x00)) end--;
  return start === 0 && end === bytes.byteLength ? bytes : bytes.subarray(start, end);
}

function hasValidPDFHeader(bytes) {
  return (
    bytes &&
    bytes.byteLength >= 8 &&
    bytes[0] === 0x25 && // %
    bytes[1] === 0x50 && // P
    bytes[2] === 0x44 && // D
    bytes[3] === 0x46 && // F
    bytes[4] === 0x2d    // -
  );
}

async function convertPostScriptToPDF({ jobID, psBytes, gsBaseUrl, fallbackGsBaseUrl }) {
  const cleanedPS = stripPostScriptEOT(psBytes instanceof Uint8Array ? psBytes : new Uint8Array(psBytes));
  if (cleanedPS.byteLength === 0) {
    throw new Error('Print job contained no PostScript data.');
  }

  const startGhostscript = await ensureGhostscriptLoaded(gsBaseUrl, fallbackGsBaseUrl, jobID);

  self.postMessage({
    type: 'progress',
    jobID,
    isConverting: true,
    message: 'Converting Classic Mac PostScript to PDF...',
  });

  const stdout = [];
  const stderr = [];

  const mod = await startGhostscript({
    noInitialRun: true,
    print: (line) => { if (line) stdout.push(String(line)); },
    printErr: (line) => { if (line) stderr.push(String(line)); },
  });

  mod.FS.writeFile('/input.ps', cleanedPS);

  let exitCode = 0;
  try {
    exitCode = mod.callMain([
      // At most 768 MB of memory, as in the desktop app. An endless array would otherwise fill all there is.
      '-K786432',
      '-dNOPAUSE',
      '-dBATCH',
      '-dSAFER',
      '-dQUIET',
      '-sDEVICE=pdfwrite',
      '-dAutoRotatePages=/PageByPage',
      '-sOutputFile=/output.pdf',
      '/input.ps',
    ]);
  } catch (err) {
    // Emscripten ExitStatus carries `.status`
    if (err && typeof err.status === 'number') {
      exitCode = err.status;
    } else {
      throw new Error(`Ghostscript execution failed: ${err?.message || err}`);
    }
  }

  let pdfBytes = null;
  try {
    pdfBytes = mod.FS.readFile('/output.pdf', { encoding: 'binary' });
  } catch {
    pdfBytes = null;
  }

  if (exitCode !== 0 || !hasValidPDFHeader(pdfBytes)) {
    const diag = stderr.filter(Boolean).slice(-4).join(' | ')
      || stdout.filter(Boolean).slice(-2).join(' | ')
      || `exit code ${exitCode}`;
    throw new Error(`Ghostscript PDF conversion failed (${diag})`);
  }

  // Copy into a standalone transferable Uint8Array so WASM memory can be GC'd cleanly.
  const out = new Uint8Array(pdfBytes.byteLength);
  out.set(pdfBytes);
  return out;
}

// PrintPDFManager sends the next job when this one is done.
self.onmessage = async (event) => {
  const msg = event.data;
  if (!msg || msg.type !== 'convert') return;

  try {
    const pdfBytes = await convertPostScriptToPDF(msg);
    self.postMessage(
      {
        type: 'done',
        jobID: msg.jobID,
        pdfBytes,
      },
      [pdfBytes.buffer],
    );
  } catch (err) {
    self.postMessage({
      type: 'error',
      jobID: msg.jobID,
      message: String(err?.message || err),
    });
  }
};
