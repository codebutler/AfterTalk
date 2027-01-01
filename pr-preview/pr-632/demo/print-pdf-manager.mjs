// print-pdf-manager.mjs
// Browser-side Virtual Print Server PDF pipeline for AfterTalk WASI demo:
// 1. Lazy-spawns `gs-worker.mjs` ONLY when a PostScript job is received (zero boot overhead).
// 2. Converts LaserWriter 8 PostScript jobs to verified %PDF-1.x documents via Ghostscript WASM.
// 3. Always delivers a `.pdf` browser download (never `.ps`), caches Blob URLs for re-open/download
//    from AfterTalk's Printing Activity window, and shows a Classic Mac OS 9 Platinum banner.

const DEFAULT_R2_GS_BASE = 'https://pub-742393e1cc9f4f34954b771bd0b10935.r2.dev/demo/gs/';

// Longest time Ghostscript may work on one job, the same as in the desktop app. A PostScript job is a program, which
// may never end.
const CONVERSION_TIMEOUT_MS = 2 * 60 * 1000;

function ensurePDFFilename(name) {
  const cleaned = String(name || 'AfterTalk_Print_Job')
    .replace(/[\x00-\x1f\x7f/\\:*?"<>|]+/g, '_')
    .trim();
  const stem = cleaned.replace(/\.(pdf|ps)$/i, '').replace(/^[._\s]+|[._\s]+$/g, '');
  return `${stem || 'AfterTalk_Print_Job'}.pdf`;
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

function formatByteSize(bytes) {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
}

export class PrintPDFManager {
  constructor({
    bannerEl,
    gsBaseUrl,
    fallbackGsBaseUrl = DEFAULT_R2_GS_BASE,
    onJobStatus,
    onOpenQueue,
  }) {
    this.bannerEl = bannerEl;
    this.gsBaseUrl = gsBaseUrl || fallbackGsBaseUrl;
    this.fallbackGsBaseUrl = fallbackGsBaseUrl;
    this.onJobStatus = onJobStatus;
    this.onOpenQueue = onOpenQueue;

    this.worker = null;
    /** The job that the worker converts now: `{ jobID, psBytes, resolve, reject, timer }`. */
    this.conversion = null;
    /** The jobs after it. */
    this.waitingConversions = [];
    this.jobs = new Map();
    this.jobOrder = [];
    this.activeBannerJobID = null;
  }

  _ensureWorker() {
    if (this.worker) return this.worker;
    const worker = new Worker(new URL('./gs-worker.mjs', import.meta.url), { type: 'module' });
    worker.onmessage = (event) => this._handleWorkerMessage(event.data);
    worker.onerror = (err) => {
      const msg = `Ghostscript worker failed: ${err?.message || 'unknown error'}`;
      console.error('[AfterTalk Print]', msg, err);
      this._stopWorker(new Error(msg));
    };
    this.worker = worker;
    return worker;
  }

  _handleWorkerMessage(msg) {
    if (!msg || !msg.jobID) return;
    const rec = this.jobs.get(msg.jobID);

    if (msg.type === 'progress') {
      if (msg.isConverting && this.conversion?.jobID === msg.jobID) {
        // Only now, because loading Ghostscript can take longer on a slow connection.
        clearTimeout(this.conversion.timer);
        this.conversion.timer = setTimeout(
          () => this._stopWorker(new Error('The print job took too long to convert.')), CONVERSION_TIMEOUT_MS,
        );
      }
      if (rec) {
        rec.detail = msg.message || 'Converting PostScript to PDF...';
        this.onJobStatus?.(rec.jobID, 0, 0, rec.detail, rec.filename);
        this._renderBanner(rec);
      }
      return;
    }

    if (msg.type === 'done') {
      this._finishConversion(msg.jobID)?.resolve(msg.pdfBytes);
      return;
    }

    if (msg.type === 'error') {
      this._finishConversion(msg.jobID)?.reject(new Error(msg.message || 'PostScript to PDF conversion failed.'));
    }
  }

  async handlePrintJob(meta, rawBytes) {
    const jobID = String(meta?.jobID || `job-${Date.now()}`);
    const filename = ensurePDFFilename(meta?.suggestedFilename || meta?.documentTitle || 'Print Job');
    const title = String(meta?.documentTitle || filename.replace(/\.pdf$/i, ''));
    const printerName = String(meta?.printerName || 'AfterTalk LaserWriter');
    const printerType = String(meta?.printerType || 'laserwriter').toLowerCase();
    const fromAddress = String(meta?.fromAddress || '');
    const payloadKind = String(meta?.payloadKind || 'postscript');

    const record = {
      jobID,
      title,
      filename,
      printerName,
      printerType,
      fromAddress,
      payloadKind,
      sourceByteCount: rawBytes?.byteLength || 0,
      pdfBytes: null,
      pdfByteCount: 0,
      blobUrl: null,
      status: 'converting',
      detail: payloadKind === 'postscript'
        ? 'Converting PostScript to PDF with Ghostscript...'
        : 'Preparing PDF...',
      error: null,
      createdAt: Date.now(),
      autoDownloadTriggered: false,
    };

    this.jobs.set(jobID, record);
    this.jobOrder.unshift(jobID);
    this._renderBanner(record);

    try {
      let pdfBytes;
      if (payloadKind === 'pdf') {
        pdfBytes = rawBytes instanceof Uint8Array ? rawBytes : new Uint8Array(rawBytes);
      } else {
        pdfBytes = await this._convertViaWorker(jobID, rawBytes);
      }

      if (!hasValidPDFHeader(pdfBytes)) {
        throw new Error('Converted output was not a valid %PDF- document.');
      }

      const blob = new Blob([pdfBytes], { type: 'application/pdf' });
      const blobUrl = URL.createObjectURL(blob);

      record.pdfBytes = pdfBytes;
      record.pdfByteCount = pdfBytes.byteLength;
      record.blobUrl = blobUrl;
      record.status = 'ready';
      record.detail = `PDF ready (${filename}, ${formatByteSize(pdfBytes.byteLength)})`;
      record.error = null;

      this.onJobStatus?.(jobID, 1, pdfBytes.byteLength, record.detail, filename);
      this._triggerDownload(record);
      this._renderBanner(record);
    } catch (err) {
      const message = String(err?.message || err || 'PostScript to PDF conversion failed.');
      console.error(`[AfterTalk Print] Job ${jobID} (${title}) failed:`, err);
      record.status = 'error';
      record.error = message;
      record.detail = message;
      this.onJobStatus?.(jobID, -1, 0, message, filename);
      this._renderBanner(record);
    }
  }

  _convertViaWorker(jobID, psBytes) {
    const copy = new Uint8Array(psBytes.byteLength);
    copy.set(psBytes);
    return new Promise((resolve, reject) => {
      this.waitingConversions.push({ jobID, psBytes: copy, resolve, reject, timer: null });
      this._startNextConversion();
    });
  }

  /** Gives the worker the next job. It gets one at a time, so that stopping it loses no other. */
  _startNextConversion() {
    if (this.conversion || this.waitingConversions.length === 0) return;
    this.conversion = this.waitingConversions.shift();
    const { jobID, psBytes } = this.conversion;
    this._ensureWorker().postMessage(
      {
        type: 'convert',
        jobID,
        psBytes,
        gsBaseUrl: this.gsBaseUrl,
        fallbackGsBaseUrl: this.fallbackGsBaseUrl,
      },
      [psBytes.buffer],
    );
  }

  /** Ends the job that is being converted, if it is `jobID`, and starts the next. */
  _finishConversion(jobID) {
    const finished = this.conversion;
    if (!finished || finished.jobID !== jobID) return null;
    clearTimeout(finished.timer);
    this.conversion = null;
    this._startNextConversion();
    return finished;
  }

  /** Stops the worker, whose job fails with `error`. Nothing else interrupts Ghostscript. The next job gets a new worker. */
  _stopWorker(error) {
    this.worker?.terminate();
    this.worker = null;
    if (this.conversion) this._finishConversion(this.conversion.jobID).reject(error);
  }

  _triggerDownload(record) {
    if (!record?.blobUrl) return false;
    const a = document.createElement('a');
    a.href = record.blobUrl;
    a.download = record.filename;
    a.rel = 'noopener';
    document.body.appendChild(a);
    a.click();
    a.remove();
    record.autoDownloadTriggered = true;
    return true;
  }

  openJob(jobID, { download = false } = {}) {
    const record = this.jobs.get(jobID);
    if (!record || record.status !== 'ready' || !record.blobUrl) return false;
    if (download) {
      return this._triggerDownload(record);
    }
    // With `noopener`, `window.open` returns null whether or not a window has opened (HTML Standard,
    // "window open steps"). The new page is our own PDF, so take the link to this page away by hand.
    const opened = window.open(record.blobUrl, '_blank');
    if (!opened) return this._triggerDownload(record); // blocked
    try { opened.opener = null; } catch {}
    return true;
  }

  dismissBanner() {
    this.activeBannerJobID = null;
    if (this.bannerEl) {
      this.bannerEl.classList.add('hidden');
      this.bannerEl.innerHTML = '';
    }
  }

  _renderBanner(record) {
    if (!this.bannerEl) return;
    this.activeBannerJobID = record.jobID;
    this.bannerEl.classList.remove('hidden');
    this.bannerEl.dataset.jobId = record.jobID;
    this.bannerEl.dataset.status = record.status;

    const headerTitle = record.status === 'ready'
      ? `Printed "${record.filename}"`
      : record.status === 'error'
        ? `Print Error — "${record.title}"`
        : `Printing "${record.title}"…`;

    const subtitle = record.status === 'ready'
      ? `${record.printerName} · ${formatByteSize(record.pdfByteCount)} PDF`
      : record.detail;

    this.bannerEl.innerHTML = '';

    const icon = document.createElement('img');
    const isImageWriter = record.printerType === 'imagewriter' || record.printerType === 'lq';
    icon.src = isImageWriter ? './assets/Icons/imageWriter_32.png' : './assets/Icons/laserWriter_32.png';
    icon.alt = '';
    icon.width = 24;
    icon.height = 24;
    icon.className = 'print-banner-icon';

    const copy = document.createElement('div');
    copy.className = 'print-banner-copy';
    const titleEl = document.createElement('div');
    titleEl.className = 'print-banner-title';
    titleEl.textContent = headerTitle;
    const subEl = document.createElement('div');
    subEl.className = 'print-banner-sub';
    subEl.textContent = subtitle;
    copy.appendChild(titleEl);
    copy.appendChild(subEl);

    const actions = document.createElement('div');
    actions.className = 'print-banner-actions';

    if (record.status === 'ready') {
      const openBtn = document.createElement('button');
      openBtn.type = 'button';
      openBtn.className = 'plat-btn plat-btn-default';
      openBtn.textContent = 'Open PDF';
      openBtn.addEventListener('click', () => this.openJob(record.jobID, { download: false }));

      const dlBtn = document.createElement('button');
      dlBtn.type = 'button';
      dlBtn.className = 'plat-btn';
      dlBtn.textContent = 'Download';
      dlBtn.addEventListener('click', () => this.openJob(record.jobID, { download: true }));

      actions.appendChild(openBtn);
      actions.appendChild(dlBtn);
    }

    if (this.onOpenQueue) {
      const queueBtn = document.createElement('button');
      queueBtn.type = 'button';
      queueBtn.className = 'plat-btn';
      queueBtn.textContent = 'Queue…';
      queueBtn.addEventListener('click', () => this.onOpenQueue());
      actions.appendChild(queueBtn);
    }

    const closeBtn = document.createElement('button');
    closeBtn.type = 'button';
    closeBtn.className = 'plat-btn print-banner-close';
    closeBtn.title = 'Dismiss';
    closeBtn.textContent = '×';
    closeBtn.addEventListener('click', () => this.dismissBanner());
    actions.appendChild(closeBtn);

    this.bannerEl.appendChild(icon);
    this.bannerEl.appendChild(copy);
    this.bannerEl.appendChild(actions);
  }

  getJobsSummary() {
    return this.jobOrder.map((id) => {
      const r = this.jobs.get(id);
      return {
        jobID: r.jobID,
        title: r.title,
        filename: r.filename,
        printerName: r.printerName,
        fromAddress: r.fromAddress,
        status: r.status,
        detail: r.detail,
        error: r.error,
        sourceByteCount: r.sourceByteCount,
        pdfByteCount: r.pdfByteCount,
        hasBlobUrl: Boolean(r.blobUrl),
        autoDownloadTriggered: r.autoDownloadTriggered,
      };
    });
  }

  getJobPDFBase64(jobID) {
    const r = jobID ? this.jobs.get(jobID) : this.jobs.get(this.jobOrder[0]);
    if (!r || !r.pdfBytes) return null;
    let bin = '';
    const bytes = r.pdfBytes;
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(bin);
  }

  hasWorkerStarted() {
    return this.worker !== null;
  }
}
