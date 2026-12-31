// webaudio-ana.mjs
// Browser WebAudio + `getUserMedia()` live microphone capture & voice playback bridge
// for Apple Network Assistant (ANA 4.0) Audio Announce (`0x0032` / `0x0033`) and
// Two-Way Voice Talk inside the AfterTalk WebAssembly browser desktop demo (`/demo/`).
//
// Wire & Host PCM Format (matching `ANAAudioCodec.swift` & `ANAAudioHostIO.swift`):
// - Sample Rate: 22,050 Hz default (`0x56220000` Fixed 16.16; supports 11,025 / 22,254.545 Hz)
// - Channels: 1 (mono; multi-channel mic inputs are downmixed cleanly)
// - Host Bridge PCM: Signed 16-bit little-endian linear PCM (`Int16` LE, 2 bytes/sample)
// - Capture Frame Size: 1,104 mono samples (~50.07 ms @ 22,050 Hz, divisible by 6 so
//   Apple MACE 3:1 `MAC3` & MACE 6:1 `MAC6` 6-sample frames never pad mid-stream)
//
// COEP `require-corp` Compatibility:
// - The `AudioWorkletProcessor` module is loaded from a same-origin `Blob` URL
//   (`type: 'application/javascript'`), which inherits the document's cross-origin
//   isolation context with zero CORS or CORP failures.
// - Falls back gracefully to `ScriptProcessorNode` (capture) + scheduled
//   `AudioBufferSourceNode` ring queue (playback) when `AudioWorklet` is unavailable.

export const ANA_AUDIO_DEFAULT_SAMPLE_RATE = 22050;
export const ANA_AUDIO_DEFAULT_FRAME_SAMPLES = 1104; // ~50 ms @ 22,050 Hz; divisible by 6 for MACE
export const ANA_AUDIO_MAX_PLAYBACK_BUFFER_SECONDS = 1.5;

/**
 * Aligns a capture frame sample count to a multiple of 6 samples (minimum 60)
 * matching `ANAAudioCapture.init` in `ANAAudioHostIO.swift` so MACE 3:1 / 6:1
 * 6-sample atomic frames never pad mid-stream.
 */
export function alignFrameSamples(samples) {
  const n = Math.floor(Number(samples) || ANA_AUDIO_DEFAULT_FRAME_SAMPLES);
  return Math.max(60, Math.floor(n / 6) * 6);
}

/**
 * Converts normalized mono floating-point samples (`-1.0...1.0`) to signed 16-bit
 * little-endian PCM bytes (`Uint8Array` of length `samples.length * 2`).
 */
export function float32ToInt16LE(samples) {
  const len = samples ? samples.length : 0;
  const out = new Uint8Array(len * 2);
  const dv = new DataView(out.buffer);
  for (let i = 0; i < len; i++) {
    const clamped = Math.max(-1.0, Math.min(1.0, samples[i]));
    const s16 = Math.max(-32768, Math.min(32767, Math.round(clamped * 32767.0)));
    dv.setInt16(i * 2, s16, true);
  }
  return out;
}

/**
 * Converts signed 16-bit little-endian mono PCM bytes (`Uint8Array`) to normalized
 * floating-point samples (`Float32Array` in `-1.0...1.0`).
 */
export function int16LEToFloat32(bytes) {
  if (!bytes || bytes.byteLength < 2) return new Float32Array(0);
  const count = Math.floor(bytes.byteLength / 2);
  const dv = new DataView(bytes.buffer, bytes.byteOffset, count * 2);
  const out = new Float32Array(count);
  for (let i = 0; i < count; i++) {
    out[i] = dv.getInt16(i * 2, true) / 32768.0;
  }
  return out;
}

/**
 * Downmixes an array of WebAudio channel `Float32Array` buffers into a single mono
 * `Float32Array`. Returns a fresh `Float32Array` copy safe to hold across callbacks.
 */
export function downmixToMono(channels) {
  if (!channels || channels.length === 0) return new Float32Array(0);
  const first = channels[0];
  if (!first || first.length === 0) return new Float32Array(0);
  const frameCount = first.length;
  if (channels.length === 1) {
    return new Float32Array(first);
  }
  const mono = new Float32Array(frameCount);
  const inv = 1.0 / channels.length;
  for (let ch = 0; ch < channels.length; ch++) {
    const src = channels[ch];
    if (!src) continue;
    const n = Math.min(frameCount, src.length);
    for (let i = 0; i < n; i++) {
      mono[i] += src[i] * inv;
    }
  }
  return mono;
}

/**
 * Stateful streaming linear resampler preserving fractional phase and the trailing
 * input sample across consecutive audio blocks so block boundaries never introduce
 * phase discontinuities or audible clicks.
 */
export class LinearResampler {
  constructor(inputRate, outputRate) {
    this.inputRate = Math.max(1000, Number(inputRate) || 48000);
    this.outputRate = Math.max(1000, Number(outputRate) || ANA_AUDIO_DEFAULT_SAMPLE_RATE);
    this.step = this.inputRate / this.outputRate;
    this.phase = 0.0;
    this.hasPrev = false;
    this.prevSample = 0.0;
  }

  reset() {
    this.phase = 0.0;
    this.hasPrev = false;
    this.prevSample = 0.0;
  }

  setRates(inputRate, outputRate) {
    const nextIn = Math.max(1000, Number(inputRate) || this.inputRate);
    const nextOut = Math.max(1000, Number(outputRate) || this.outputRate);
    if (Math.abs(nextIn - this.inputRate) > 0.5 || Math.abs(nextOut - this.outputRate) > 0.5) {
      this.inputRate = nextIn;
      this.outputRate = nextOut;
      this.step = this.inputRate / this.outputRate;
      this.reset();
    }
  }

  /**
   * Resamples one mono `Float32Array` block from `inputRate` to `outputRate`.
   */
  process(input) {
    if (!input || input.length === 0) return new Float32Array(0);
    if (Math.abs(this.inputRate - this.outputRate) < 0.5) {
      this.prevSample = input[input.length - 1];
      this.hasPrev = true;
      return new Float32Array(input);
    }

    const n = input.length;
    // Virtual index -1 maps to `this.prevSample` (or `input[0]` on the first block).
    const prev = this.hasPrev ? this.prevSample : input[0];
    const maxOut = Math.ceil((n + 1) / this.step) + 2;
    const tmp = new Float32Array(maxOut);
    let outLen = 0;

    let pos = this.phase;
    while (pos < n - 1) {
      let s0;
      let s1;
      let frac;
      if (pos < 0) {
        s0 = prev;
        s1 = input[0];
        frac = pos + 1.0;
      } else {
        const idx0 = Math.floor(pos);
        frac = pos - idx0;
        s0 = input[idx0];
        s1 = input[idx0 + 1];
      }
      tmp[outLen++] = s0 + (s1 - s0) * frac;
      pos += this.step;
    }

    // Carry fractional position relative to the next block's index 0 (which follows `input[n - 1]`).
    this.phase = pos - n;
    this.prevSample = input[n - 1];
    this.hasPrev = true;
    return tmp.subarray(0, outLen);
  }
}

/**
 * Accumulates arbitrary-length resampled mono `Float32Array` blocks and emits exact
 * fixed-size signed 16-bit LE PCM frames (`frameSamples * 2` bytes, aligned to 6 samples
 * for Apple MACE 3:1 / 6:1).
 */
export class MonoPCMFrameAccumulator {
  constructor(frameSamples = ANA_AUDIO_DEFAULT_FRAME_SAMPLES) {
    this.frameSamples = alignFrameSamples(frameSamples);
    this._buf = new Float32Array(this.frameSamples);
    this._filled = 0;
  }

  reset() {
    this._filled = 0;
  }

  /**
   * Pushes mono float samples and invokes `onFrame(int16LEBytes, sampleCount)` for
   * each complete frame emitted. Returns the number of frames emitted.
   */
  push(samples, onFrame) {
    if (!samples || samples.length === 0) return 0;
    let offset = 0;
    let emitted = 0;
    while (offset < samples.length) {
      const need = this.frameSamples - this._filled;
      const take = Math.min(need, samples.length - offset);
      this._buf.set(samples.subarray(offset, offset + take), this._filled);
      this._filled += take;
      offset += take;
      if (this._filled === this.frameSamples) {
        const bytes = float32ToInt16LE(this._buf);
        this._filled = 0;
        emitted++;
        onFrame?.(bytes, this.frameSamples);
      }
    }
    return emitted;
  }

  /**
   * Flushes any trailing partial frame padded with silence to the nearest 6-sample
   * MACE boundary, if non-empty.
   */
  flush(onFrame) {
    if (this._filled === 0) return 0;
    const paddedSamples = Math.ceil(this._filled / 6) * 6;
    const slice = new Float32Array(paddedSamples);
    slice.set(this._buf.subarray(0, this._filled), 0);
    this._filled = 0;
    onFrame?.(float32ToInt16LE(slice), paddedSamples);
    return 1;
  }
}

/**
 * Bounded circular mono `Float32` playback ring buffer matching `ANAAudioPlayer`
 * (`ANAAudioHostIO.swift`): drops oldest queued samples on overflow so network jitter
 * never builds up runaway latency, and outputs clean silence on underrun.
 */
export class PCMPlaybackRingBuffer {
  constructor(capacitySamples = Math.round(48000 * ANA_AUDIO_MAX_PLAYBACK_BUFFER_SECONDS)) {
    this.capacity = Math.max(1024, Math.floor(capacitySamples));
    this._ring = new Float32Array(this.capacity);
    this._readIdx = 0;
    this._writeIdx = 0;
    this._count = 0;
    this.droppedSamples = 0;
    this.underruns = 0;
    this.totalPushed = 0;
    this.totalPulled = 0;
  }

  get available() {
    return this._count;
  }

  clear() {
    this._readIdx = 0;
    this._writeIdx = 0;
    this._count = 0;
  }

  push(samples) {
    if (!samples || samples.length === 0) return 0;
    const n = samples.length;
    this.totalPushed += n;

    // If a single push exceeds capacity, keep only its freshest trailing `capacity` samples.
    let src = samples;
    if (n > this.capacity) {
      this.droppedSamples += n - this.capacity;
      src = samples.subarray(n - this.capacity);
    }

    const free = this.capacity - this._count;
    if (src.length > free) {
      const drop = src.length - free;
      this._readIdx = (this._readIdx + drop) % this.capacity;
      this._count -= drop;
      this.droppedSamples += drop;
    }

    const first = Math.min(src.length, this.capacity - this._writeIdx);
    this._ring.set(src.subarray(0, first), this._writeIdx);
    const rest = src.length - first;
    if (rest > 0) {
      this._ring.set(src.subarray(first), 0);
    }
    this._writeIdx = (this._writeIdx + src.length) % this.capacity;
    this._count += src.length;
    return src.length;
  }

  /**
   * Pulls up to `out.length` samples into `out`, zero-filling any shortfall on underrun.
   * Returns the number of real audio samples pulled.
   */
  pull(out) {
    const need = out.length;
    const take = Math.min(need, this._count);
    if (take > 0) {
      const first = Math.min(take, this.capacity - this._readIdx);
      out.set(this._ring.subarray(this._readIdx, this._readIdx + first), 0);
      const rest = take - first;
      if (rest > 0) {
        out.set(this._ring.subarray(0, rest), first);
      }
      this._readIdx = (this._readIdx + take) % this.capacity;
      this._count -= take;
      this.totalPulled += take;
    }
    if (take < need) {
      out.fill(0, take);
      this.underruns++;
    }
    return take;
  }
}

/**
 * Formats a browser `getUserMedia()` / WebAudio error into a clear, actionable
 * single-line status message for AfterTalk's Platinum Audio dialog.
 */
export function formatMediaError(err) {
  const name = err?.name || '';
  const msg = String(err?.message || err || '');
  if (name === 'NotAllowedError' || name === 'PermissionDeniedError') {
    return 'Microphone permission denied — allow mic access in your browser and try again.';
  }
  if (name === 'NotFoundError' || name === 'DevicesNotFoundError') {
    return 'No microphone detected on this device.';
  }
  if (name === 'NotReadableError' || name === 'TrackStartError') {
    return 'Microphone is busy or unavailable in another application.';
  }
  if (name === 'SecurityError') {
    return 'Microphone access requires a secure context (HTTPS or localhost).';
  }
  if (name === 'OverconstrainedError') {
    return 'Browser microphone does not match requested audio constraints.';
  }
  return msg ? `Microphone error: ${msg}` : 'Could not open browser microphone.';
}

// Standalone AudioWorkletProcessor bundle loaded via Blob URL (100% COEP `require-corp` safe).
const WORKLET_PROCESSOR_SOURCE = `
class AfterTalkANACaptureProcessor extends AudioWorkletProcessor {
  constructor(options) {
    super();
    const opts = (options && options.processorOptions) || {};
    this._batchSize = Math.max(256, Number(opts.batchSize) || 1024);
    this._buf = new Float32Array(this._batchSize);
    this._filled = 0;
    this._stopped = false;
    this.port.onmessage = (ev) => {
      if (ev.data && ev.data.type === 'stop') {
        this._stopped = true;
      }
    };
  }

  process(inputs) {
    if (this._stopped) return false;
    const input = inputs && inputs[0];
    if (!input || input.length === 0 || !input[0]) return true;
    const chCount = input.length;
    const n = input[0].length;
    const inv = 1.0 / chCount;

    for (let i = 0; i < n; i++) {
      let s = 0;
      for (let ch = 0; ch < chCount; ch++) {
        s += input[ch][i];
      }
      this._buf[this._filled++] = s * inv;
      if (this._filled === this._batchSize) {
        const out = this._buf;
        this._buf = new Float32Array(this._batchSize);
        this._filled = 0;
        this.port.postMessage({ type: 'pcm', samples: out }, [out.buffer]);
      }
    }
    return true;
  }
}

class AfterTalkANAPlaybackProcessor extends AudioWorkletProcessor {
  constructor(options) {
    super();
    const opts = (options && options.processorOptions) || {};
    const maxSec = Number(opts.maxBufferSeconds) || 1.5;
    this._cap = Math.max(2048, Math.round(sampleRate * maxSec));
    this._ring = new Float32Array(this._cap);
    this._readIdx = 0;
    this._writeIdx = 0;
    this._count = 0;
    this._stopped = false;

    this.port.onmessage = (ev) => {
      const msg = ev.data;
      if (!msg) return;
      if (msg.type === 'stop') {
        this._stopped = true;
        this._count = 0;
        this._readIdx = 0;
        this._writeIdx = 0;
        return;
      }
      if (msg.type === 'clear') {
        this._count = 0;
        this._readIdx = 0;
        this._writeIdx = 0;
        return;
      }
      if (msg.type === 'pcm' && msg.samples) {
        let src = msg.samples;
        if (src.length > this._cap) {
          src = src.subarray(src.length - this._cap);
        }
        const free = this._cap - this._count;
        if (src.length > free) {
          const drop = src.length - free;
          this._readIdx = (this._readIdx + drop) % this._cap;
          this._count -= drop;
        }
        const first = Math.min(src.length, this._cap - this._writeIdx);
        this._ring.set(src.subarray(0, first), this._writeIdx);
        const rest = src.length - first;
        if (rest > 0) {
          this._ring.set(src.subarray(first), 0);
        }
        this._writeIdx = (this._writeIdx + src.length) % this._cap;
        this._count += src.length;
      }
    };
  }

  process(_inputs, outputs) {
    if (this._stopped) return false;
    const output = outputs && outputs[0];
    if (!output || output.length === 0 || !output[0]) return true;
    const ch0 = output[0];
    const need = ch0.length;
    const take = Math.min(need, this._count);
    if (take > 0) {
      const first = Math.min(take, this._cap - this._readIdx);
      ch0.set(this._ring.subarray(this._readIdx, this._readIdx + first), 0);
      const rest = take - first;
      if (rest > 0) {
        ch0.set(this._ring.subarray(0, rest), first);
      }
      this._readIdx = (this._readIdx + take) % this._cap;
      this._count -= take;
    }
    if (take < need) {
      ch0.fill(0, take);
    }
    for (let ch = 1; ch < output.length; ch++) {
      output[ch].set(ch0);
    }
    return true;
  }
}

registerProcessor('aftertalk-ana-capture', AfterTalkANACaptureProcessor);
registerProcessor('aftertalk-ana-playback', AfterTalkANAPlaybackProcessor);
`;

/**
 * Browser WebAudio + `getUserMedia()` live voice bridge connecting browser audio
 * hardware to `AfterTalkGUI.wasm` (`aftertalk_ana_audio_rx_pcm` / `aftertalk_ana_audio_tx_pcm`).
 */
export class WebAudioANABridge {
  constructor({
    onCapturePCM,
    onCaptureState,
    audioContextFactory = null,
    mediaDevices = null,
  } = {}) {
    this._onCapturePCM = onCapturePCM;
    this._onCaptureState = onCaptureState;
    this._audioContextFactory = audioContextFactory;
    this._mediaDevices = mediaDevices;

    this._ctx = null;
    this._workletLoaded = false;
    this._workletLoadPromise = null;
    this._workletFailed = false;

    // Capture state
    this._captureGen = 0;
    this._activeCaptureRequestId = 0;
    this._isCapturing = false;
    this._captureStream = null;
    this._captureSource = null;
    this._captureNode = null;
    this._captureSinkGain = null;
    this._captureResampler = null;
    this._captureAccumulator = null;
    this._captureMode = 'none';

    // Playback state
    this._isPlaying = false;
    this._playbackNode = null;
    this._playbackResampler = null;
    this._playbackInputRate = ANA_AUDIO_DEFAULT_SAMPLE_RATE;
    this._playbackMode = 'none';
    this._nextScheduleTime = 0;
    this._scheduledSources = new Set();

    // Diagnostic stats
    this.stats = {
      captureStartAttempts: 0,
      captureFramesSent: 0,
      captureSamplesSent: 0,
      playbackFramesReceived: 0,
      playbackSamplesReceived: 0,
      lastError: null,
    };
  }

  _getMediaDevices() {
    if (this._mediaDevices) return this._mediaDevices;
    return typeof navigator !== 'undefined' ? navigator.mediaDevices : null;
  }

  _ensureContext() {
    if (!this._ctx) {
      if (this._audioContextFactory) {
        this._ctx = this._audioContextFactory();
      } else {
        const AudioCtx = (typeof window !== 'undefined')
          ? (window.AudioContext || window.webkitAudioContext)
          : null;
        if (!AudioCtx) return null;
        this._ctx = new AudioCtx();
      }
    }
    if (this._ctx && this._ctx.state === 'suspended' && typeof this._ctx.resume === 'function') {
      this._ctx.resume().catch(() => {});
    }
    return this._ctx;
  }

  async _ensureWorkletLoaded(ctx) {
    if (this._workletLoaded) return true;
    if (this._workletFailed) return false;
    if (!ctx?.audioWorklet || typeof ctx.audioWorklet.addModule !== 'function' || typeof AudioWorkletNode === 'undefined') {
      this._workletFailed = true;
      return false;
    }
    if (!this._workletLoadPromise) {
      this._workletLoadPromise = (async () => {
        const blob = new Blob([WORKLET_PROCESSOR_SOURCE], { type: 'application/javascript' });
        const url = URL.createObjectURL(blob);
        try {
          await ctx.audioWorklet.addModule(url);
          this._workletLoaded = true;
          return true;
        } catch (err) {
          console.warn('[AfterTalk WebAudio] AudioWorklet unavailable, using fallback:', err);
          this._workletFailed = true;
          return false;
        } finally {
          URL.revokeObjectURL(url);
        }
      })();
    }
    return this._workletLoadPromise;
  }

  /**
   * Begins live browser microphone capture via `getUserMedia({ audio: true })`,
   * resamples to `sampleRateHz` mono 16-bit LE PCM in `frameSamples` chunks, and
   * reports startup result via `onCaptureState(requestId, state, errorMsg)`.
   */
  startCapture(
    requestId,
    sampleRateHz = ANA_AUDIO_DEFAULT_SAMPLE_RATE,
    frameSamples = ANA_AUDIO_DEFAULT_FRAME_SAMPLES,
  ) {
    this.stopCapture();
    const gen = ++this._captureGen;
    this._activeCaptureRequestId = requestId;
    this.stats.captureStartAttempts++;
    this.stats.lastError = null;

    const targetRate = Math.max(4000, Number(sampleRateHz) || ANA_AUDIO_DEFAULT_SAMPLE_RATE);
    const alignedFrame = alignFrameSamples(frameSamples);

    const mediaDevices = this._getMediaDevices();
    if (!mediaDevices || typeof mediaDevices.getUserMedia !== 'function') {
      const errMsg = (typeof window !== 'undefined' && window.isSecureContext === false)
        ? 'Microphone access requires a secure context (HTTPS or localhost).'
        : 'Browser microphone capture (getUserMedia) is unavailable.';
      this.stats.lastError = errMsg;
      queueMicrotask(() => {
        if (this._captureGen === gen) {
          this._onCaptureState?.(requestId, 0, errMsg);
        }
      });
      return 0;
    }

    (async () => {
      let stream = null;
      try {
        try {
          stream = await mediaDevices.getUserMedia({
            audio: {
              channelCount: { ideal: 1 },
              echoCancellation: true,
              noiseSuppression: true,
              autoGainControl: true,
            },
            video: false,
          });
        } catch (constraintErr) {
          if (constraintErr?.name === 'OverconstrainedError') {
            stream = await mediaDevices.getUserMedia({ audio: true, video: false });
          } else {
            throw constraintErr;
          }
        }

        // If `stopCapture()` or a newer `startCapture()` happened while awaiting permission,
        // release the newly acquired tracks immediately and abort silently.
        if (this._captureGen !== gen) {
          for (const track of stream.getTracks()) {
            try { track.stop(); } catch {}
          }
          return;
        }

        const ctx = this._ensureContext();
        if (!ctx) {
          for (const track of stream.getTracks()) {
            try { track.stop(); } catch {}
          }
          throw new Error('WebAudio AudioContext is unavailable in this browser.');
        }
        if (ctx.state === 'suspended' && typeof ctx.resume === 'function') {
          try { await ctx.resume(); } catch {}
        }

        if (this._captureGen !== gen) {
          for (const track of stream.getTracks()) {
            try { track.stop(); } catch {}
          }
          return;
        }

        const resampler = new LinearResampler(ctx.sampleRate || 48000, targetRate);
        const accumulator = new MonoPCMFrameAccumulator(alignedFrame);
        this._captureStream = stream;
        this._captureResampler = resampler;
        this._captureAccumulator = accumulator;

        const handleMonoBlock = (monoFloats) => {
          if (this._captureGen !== gen || !this._isCapturing) return;
          const resampled = resampler.process(monoFloats);
          if (resampled.length === 0) return;
          accumulator.push(resampled, (pcmBytes, sampleCount) => {
            if (this._captureGen !== gen || !this._isCapturing) return;
            this.stats.captureFramesSent++;
            this.stats.captureSamplesSent += sampleCount;
            this._onCapturePCM?.(pcmBytes, sampleCount);
          });
        };

        const source = ctx.createMediaStreamSource(stream);
        const sinkGain = ctx.createGain();
        sinkGain.gain.value = 0; // Silent sink keeps audio graph active without local speaker feedback
        sinkGain.connect(ctx.destination);
        this._captureSource = source;
        this._captureSinkGain = sinkGain;

        const useWorklet = await this._ensureWorkletLoaded(ctx);
        if (this._captureGen !== gen) {
          this._teardownCaptureNodes();
          return;
        }

        if (useWorklet) {
          const workletNode = new AudioWorkletNode(ctx, 'aftertalk-ana-capture', {
            numberOfInputs: 1,
            numberOfOutputs: 1,
            outputChannelCount: [1],
            processorOptions: { batchSize: 1024 },
          });
          workletNode.port.onmessage = (ev) => {
            if (ev.data?.type === 'pcm' && ev.data.samples) {
              handleMonoBlock(ev.data.samples);
            }
          };
          source.connect(workletNode);
          workletNode.connect(sinkGain);
          this._captureNode = workletNode;
          this._captureMode = 'worklet';
        } else if (typeof ctx.createScriptProcessor === 'function') {
          const proc = ctx.createScriptProcessor(2048, 1, 1);
          proc.onaudioprocess = (ev) => {
            const buf = ev.inputBuffer;
            const channels = [];
            for (let ch = 0; ch < buf.numberOfChannels; ch++) {
              channels.push(buf.getChannelData(ch));
            }
            handleMonoBlock(downmixToMono(channels));
          };
          source.connect(proc);
          proc.connect(sinkGain);
          this._captureNode = proc;
          this._captureMode = 'script-processor';
        } else {
          this._teardownCaptureNodes();
          throw new Error('Neither AudioWorklet nor ScriptProcessorNode is supported.');
        }

        for (const track of stream.getAudioTracks()) {
          track.addEventListener('ended', () => {
            if (this._captureGen === gen && this._isCapturing) {
              this.stopCapture();
              this._onCaptureState?.(requestId, 2, 'Microphone disconnected.');
            }
          }, { once: true });
        }

        this._isCapturing = true;
        this._onCaptureState?.(requestId, 1, '');
      } catch (err) {
        if (stream) {
          for (const track of stream.getTracks()) {
            try { track.stop(); } catch {}
          }
        }
        if (this._captureGen === gen) {
          this._teardownCaptureNodes();
          const errMsg = formatMediaError(err);
          this.stats.lastError = errMsg;
          this._onCaptureState?.(requestId, 0, errMsg);
        }
      }
    })();

    return 0;
  }

  _teardownCaptureNodes() {
    this._isCapturing = false;
    this._captureMode = 'none';
    if (this._captureNode) {
      try { this._captureNode.port?.postMessage({ type: 'stop' }); } catch {}
      try { if (this._captureNode.port) this._captureNode.port.onmessage = null; } catch {}
      try { if ('onaudioprocess' in this._captureNode) this._captureNode.onaudioprocess = null; } catch {}
      try { this._captureNode.disconnect(); } catch {}
      this._captureNode = null;
    }
    if (this._captureSource) {
      try { this._captureSource.disconnect(); } catch {}
      this._captureSource = null;
    }
    if (this._captureSinkGain) {
      try { this._captureSinkGain.disconnect(); } catch {}
      this._captureSinkGain = null;
    }
    if (this._captureStream) {
      for (const track of this._captureStream.getTracks()) {
        try { track.stop(); } catch {}
      }
      this._captureStream = null;
    }
    this._captureResampler = null;
    this._captureAccumulator = null;
  }

  /**
   * Stops live microphone capture and releases all `MediaStreamTrack`s immediately.
   */
  stopCapture() {
    this._captureGen++;
    this._activeCaptureRequestId = 0;
    this._teardownCaptureNodes();
  }

  /**
   * Initializes continuous low-latency mono playback for incoming ANA voice packets.
   */
  startPlayback(sampleRateHz = ANA_AUDIO_DEFAULT_SAMPLE_RATE) {
    this.stopPlayback();
    const ctx = this._ensureContext();
    if (!ctx) return -1;

    this._playbackInputRate = Math.max(4000, Number(sampleRateHz) || ANA_AUDIO_DEFAULT_SAMPLE_RATE);
    this._playbackResampler = new LinearResampler(this._playbackInputRate, ctx.sampleRate || 48000);
    this._isPlaying = true;
    this._nextScheduleTime = 0;
    this._playbackMode = 'scheduled';

    this._ensureWorkletLoaded(ctx).then((ok) => {
      if (!ok || !this._isPlaying || this._playbackNode) return;
      try {
        const node = new AudioWorkletNode(ctx, 'aftertalk-ana-playback', {
          numberOfInputs: 0,
          numberOfOutputs: 1,
          outputChannelCount: [1],
          processorOptions: { maxBufferSeconds: ANA_AUDIO_MAX_PLAYBACK_BUFFER_SECONDS },
        });
        node.connect(ctx.destination);
        this._playbackNode = node;
        this._playbackMode = 'worklet';
      } catch (err) {
        console.warn('[AfterTalk WebAudio] Falling back to scheduled AudioBuffer playback:', err);
      }
    });

    return 0;
  }

  /**
   * Enqueues incoming signed 16-bit LE mono PCM bytes decoded from ANA opcode `0x0033`
   * for smooth playback through the `AudioWorkletNode` ring queue (or scheduled
   * `AudioBufferSourceNode` fallback).
   */
  enqueuePlaybackPCM(int16Bytes, sampleRateHz = this._playbackInputRate) {
    if (!int16Bytes || int16Bytes.byteLength < 2) return;
    if (!this._isPlaying) {
      if (this.startPlayback(sampleRateHz) !== 0) return;
    }
    const ctx = this._ensureContext();
    if (!ctx) return;

    const rate = Math.max(4000, Number(sampleRateHz) || this._playbackInputRate);
    const floats = int16LEToFloat32(int16Bytes);
    if (floats.length === 0) return;

    this.stats.playbackFramesReceived++;
    this.stats.playbackSamplesReceived += floats.length;

    if (this._playbackNode) {
      if (!this._playbackResampler) {
        this._playbackResampler = new LinearResampler(rate, ctx.sampleRate || 48000);
      } else {
        this._playbackResampler.setRates(rate, ctx.sampleRate || 48000);
      }
      const upsampled = this._playbackResampler.process(floats);
      if (upsampled.length > 0) {
        const copy = new Float32Array(upsampled);
        this._playbackNode.port.postMessage({ type: 'pcm', samples: copy }, [copy.buffer]);
      }
      return;
    }

    // Scheduled AudioBufferSourceNode fallback ring queue
    const clampedRate = Math.max(4000, Math.min(96000, rate));
    const audioBuf = ctx.createBuffer(1, floats.length, clampedRate);
    audioBuf.copyToChannel(floats, 0);

    const now = ctx.currentTime;
    if (this._nextScheduleTime < now + 0.015 || this._nextScheduleTime > now + 0.6) {
      this._nextScheduleTime = now + 0.025;
    }
    const src = ctx.createBufferSource();
    src.buffer = audioBuf;
    src.connect(ctx.destination);
    this._scheduledSources.add(src);
    src.onended = () => {
      this._scheduledSources.delete(src);
    };
    src.start(this._nextScheduleTime);
    this._nextScheduleTime += audioBuf.duration;
  }

  /**
   * Stops voice playback and clears queued audio immediately.
   */
  stopPlayback() {
    this._isPlaying = false;
    this._playbackMode = 'none';
    this._nextScheduleTime = 0;
    if (this._playbackNode) {
      try { this._playbackNode.port.postMessage({ type: 'stop' }); } catch {}
      try { this._playbackNode.disconnect(); } catch {}
      this._playbackNode = null;
    }
    for (const src of this._scheduledSources) {
      try { src.stop(); } catch {}
      try { src.disconnect(); } catch {}
    }
    this._scheduledSources.clear();
    this._playbackResampler = null;
  }

  /**
   * Stops both capture and playback cleanly.
   */
  stopAll() {
    this.stopCapture();
    this.stopPlayback();
  }

  /**
   * Returns a live diagnostic snapshot of WebAudio capture & playback state.
   */
  getStats() {
    const activeTracks = this._captureStream
      ? this._captureStream.getTracks().filter((t) => t.readyState === 'live').length
      : 0;
    return {
      isCapturing: this._isCapturing,
      isPlaying: this._isPlaying,
      captureMode: this._captureMode,
      playbackMode: this._playbackMode,
      activeMicTracks: activeTracks,
      contextSampleRate: this._ctx?.sampleRate || 0,
      contextState: this._ctx?.state || 'uninitialized',
      ...this.stats,
    };
  }
}
