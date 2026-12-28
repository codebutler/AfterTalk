// webaudio-ana.test.mjs
// Unit tests for the browser WebAudio + getUserMedia() ANA voice bridge
// (resampling, MACE-aligned PCM framing, bounded playback ring buffer,
// error formatting, and capture/playback lifecycle).
//
// Run with:
//   node --test scripts/wasm/demo/webaudio-ana.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  ANA_AUDIO_DEFAULT_SAMPLE_RATE,
  ANA_AUDIO_DEFAULT_FRAME_SAMPLES,
  alignFrameSamples,
  float32ToInt16LE,
  int16LEToFloat32,
  downmixToMono,
  LinearResampler,
  MonoPCMFrameAccumulator,
  PCMPlaybackRingBuffer,
  formatMediaError,
  WebAudioANABridge,
} from './webaudio-ana.mjs';

test('alignFrameSamples enforces 6-sample MACE frame boundaries and minimum size', () => {
  assert.equal(ANA_AUDIO_DEFAULT_SAMPLE_RATE, 22050);
  assert.equal(ANA_AUDIO_DEFAULT_FRAME_SAMPLES, 1104);
  assert.equal(ANA_AUDIO_DEFAULT_FRAME_SAMPLES % 6, 0);
  assert.equal(alignFrameSamples(1104), 1104);
  assert.equal(alignFrameSamples(1105), 1104);
  assert.equal(alignFrameSamples(1109), 1104);
  assert.equal(alignFrameSamples(1110), 1110);
  assert.equal(alignFrameSamples(10), 60);
  assert.equal(alignFrameSamples(0), 1104);
});

test('float32ToInt16LE and int16LEToFloat32 round-trip cleanly with clamping', () => {
  const input = new Float32Array([-1.5, -1.0, -0.5, 0.0, 0.5, 1.0, 1.5]);
  const bytes = float32ToInt16LE(input);
  assert.equal(bytes.byteLength, input.length * 2);

  // Verify little-endian encoding for +0.5 (~16384 = 0x4000) and -1.0 (-32767 = 0x8001)
  const dv = new DataView(bytes.buffer);
  assert.equal(dv.getInt16(0, true), -32767);
  assert.equal(dv.getInt16(2, true), -32767);
  assert.equal(dv.getInt16(6, true), 0);
  assert.equal(dv.getInt16(10, true), 32767);
  assert.equal(dv.getInt16(12, true), 32767);

  const decoded = int16LEToFloat32(bytes);
  assert.equal(decoded.length, input.length);
  assert.ok(Math.abs(decoded[3]) < 1e-6);
  assert.ok(Math.abs(decoded[4] - 0.5) < 0.001);
  assert.ok(Math.abs(decoded[2] + 0.5) < 0.001);
  assert.ok(decoded[5] > 0.999);
});

test('downmixToMono averages stereo channels and returns an isolated copy for mono', () => {
  const left = new Float32Array([1.0, -1.0, 0.5, 0.0]);
  const right = new Float32Array([0.0, 1.0, 0.5, -0.5]);

  const stereoDown = downmixToMono([left, right]);
  assert.deepEqual(Array.from(stereoDown), [0.5, 0.0, 0.5, -0.25]);

  const monoCopy = downmixToMono([left]);
  left[0] = -0.25;
  assert.equal(monoCopy[0], 1.0);
});

test('LinearResampler preserves 440 Hz sine tone continuously across 128-sample blocks (48 kHz -> 22.05 kHz)', () => {
  const inRate = 48000;
  const outRate = 22050;
  const freq = 440;
  const durationSec = 0.25;
  const totalIn = Math.round(inRate * durationSec);

  const resampler = new LinearResampler(inRate, outRate);
  const chunks = [];
  let totalOut = 0;

  // Feed in 128-sample WebAudio AudioWorklet render quanta
  for (let offset = 0; offset < totalIn; offset += 128) {
    const len = Math.min(128, totalIn - offset);
    const block = new Float32Array(len);
    for (let i = 0; i < len; i++) {
      block[i] = Math.sin((2 * Math.PI * freq * (offset + i)) / inRate);
    }
    const out = resampler.process(block);
    chunks.push(out);
    totalOut += out.length;
  }

  const expectedOut = Math.round(outRate * durationSec);
  assert.ok(
    Math.abs(totalOut - expectedOut) <= 4,
    `Expected ~${expectedOut} output samples, got ${totalOut}`,
  );

  // Merge output and verify zero-crossing frequency matches ~440 Hz with no phase glitches
  const merged = new Float32Array(totalOut);
  let pos = 0;
  for (const c of chunks) {
    merged.set(c, pos);
    pos += c.length;
  }

  let risingZeroCrossings = 0;
  let maxJump = 0;
  for (let i = 1; i < merged.length; i++) {
    if (merged[i - 1] <= 0 && merged[i] > 0) risingZeroCrossings++;
    maxJump = Math.max(maxJump, Math.abs(merged[i] - merged[i - 1]));
  }
  const measuredFreq = risingZeroCrossings / durationSec;
  assert.ok(
    Math.abs(measuredFreq - freq) < 10,
    `Expected ~${freq} Hz after resampling, measured ${measuredFreq.toFixed(1)} Hz`,
  );
  // Smooth 440 Hz sine at 22,050 Hz has max step ~0.125; any block-boundary click would spike
  assert.ok(maxJump < 0.2, `Detected phase discontinuity jump=${maxJump}`);
});

test('LinearResampler upsamples cleanly from 22.05 kHz to 48 kHz and passes through identical rates', () => {
  const up = new LinearResampler(22050, 48000);
  const src = new Float32Array(1104);
  for (let i = 0; i < src.length; i++) src[i] = Math.sin((2 * Math.PI * 660 * i) / 22050);
  const out = up.process(src);
  const expected = Math.round((1104 * 48000) / 22050);
  assert.ok(Math.abs(out.length - expected) <= 4, `Expected ~${expected} samples, got ${out.length}`);

  const passthrough = new LinearResampler(22050, 22050);
  const same = passthrough.process(src);
  assert.equal(same.length, src.length);
  assert.ok(Math.abs(same[100] - src[100]) < 1e-6);
});

test('MonoPCMFrameAccumulator emits exact 1104-sample (2208-byte) Int16 LE frames and MACE-aligned flush', () => {
  const acc = new MonoPCMFrameAccumulator(1104);
  const frames = [];

  // Push 2500 samples in irregular chunks -> should emit 2 full 1104-sample frames, leaving 292 samples
  const chunkA = new Float32Array(700).fill(0.25);
  const chunkB = new Float32Array(1800).fill(-0.25);

  const countA = acc.push(chunkA, (bytes, n) => frames.push({ bytes, n }));
  const countB = acc.push(chunkB, (bytes, n) => frames.push({ bytes, n }));

  assert.equal(countA, 0);
  assert.equal(countB, 2);
  assert.equal(frames.length, 2);
  assert.equal(frames[0].n, 1104);
  assert.equal(frames[0].bytes.byteLength, 2208);
  assert.equal(frames[1].n, 1104);
  assert.equal(frames[1].bytes.byteLength, 2208);

  // Flush remaining 292 samples -> padded to 294 (next multiple of 6 for MACE)
  const flushed = acc.flush((bytes, n) => frames.push({ bytes, n }));
  assert.equal(flushed, 1);
  assert.equal(frames[2].n, 294);
  assert.equal(frames[2].n % 6, 0);
  assert.equal(frames[2].bytes.byteLength, 588);
});

test('PCMPlaybackRingBuffer preserves FIFO order, bounds overflow latency, and zero-fills underruns', () => {
  const ring = new PCMPlaybackRingBuffer(1024);
  const a = new Float32Array(600);
  for (let i = 0; i < a.length; i++) a[i] = i / 600;
  ring.push(a);
  assert.equal(ring.available, 600);

  // Pull 400 samples across initial region
  const out1 = new Float32Array(400);
  assert.equal(ring.pull(out1), 400);
  assert.ok(Math.abs(out1[0] - 0) < 1e-6);
  assert.ok(Math.abs(out1[399] - 399 / 600) < 1e-6);
  assert.equal(ring.available, 200);

  // Push 900 samples -> wraps around AND overflows by 76 samples (dropping oldest)
  const b = new Float32Array(900).fill(0.75);
  ring.push(b);
  assert.equal(ring.available, 1024);
  assert.equal(ring.droppedSamples, 76);

  // Pull all 1024 + trigger underrun on extra 128 samples
  const drain = new Float32Array(1152);
  const pulled = ring.pull(drain);
  assert.equal(pulled, 1024);
  assert.equal(ring.available, 0);
  assert.equal(ring.underruns, 1);
  // Tail must be zero-filled silence
  for (let i = 1024; i < 1152; i++) {
    assert.equal(drain[i], 0);
  }
});

test('formatMediaError produces clear Platinum status messages for browser permission errors', () => {
  assert.match(formatMediaError({ name: 'NotAllowedError' }), /permission denied/i);
  assert.match(formatMediaError({ name: 'NotFoundError' }), /no microphone/i);
  assert.match(formatMediaError({ name: 'NotReadableError' }), /busy or unavailable/i);
  assert.match(formatMediaError({ name: 'SecurityError' }), /secure context/i);
  assert.match(formatMediaError(new Error('boom')), /boom/);
});

test('WebAudioANABridge captures resampled PCM frames, releases mic tracks on stop, and handles permission denial', async () => {
  // Helper creating a minimal mock AudioContext (ScriptProcessor + AudioBufferSourceNode fallback)
  function createMockAudioContext(sampleRate = 48000) {
    let processorCallback = null;
    const scheduled = [];
    const ctx = {
      sampleRate,
      state: 'running',
      currentTime: 1.0,
      destination: { kind: 'destination' },
      async resume() { this.state = 'running'; },
      createMediaStreamSource() {
        return { connect() {}, disconnect() {} };
      },
      createGain() {
        return { gain: { value: 1 }, connect() {}, disconnect() {} };
      },
      createScriptProcessor() {
        const node = {
          set onaudioprocess(fn) { processorCallback = fn; },
          get onaudioprocess() { return processorCallback; },
          connect() {},
          disconnect() {},
        };
        return node;
      },
      createBuffer(channels, length, rate) {
        const data = new Float32Array(length);
        return {
          numberOfChannels: channels,
          length,
          sampleRate: rate,
          duration: length / rate,
          copyToChannel(src) { data.set(src); },
          _data: data,
        };
      },
      createBufferSource() {
        const src = {
          buffer: null,
          startedAt: null,
          stopped: false,
          onended: null,
          connect() {},
          disconnect() {},
          start(when) { this.startedAt = when; scheduled.push(this); },
          stop() { this.stopped = true; },
        };
        return src;
      },
      triggerInput(samples) {
        if (!processorCallback) return;
        processorCallback({
          inputBuffer: {
            numberOfChannels: 1,
            getChannelData: () => samples,
          },
        });
      },
      _scheduled: scheduled,
    };
    return ctx;
  }

  // 1. Live capture & clean stop/track release
  const track = {
    readyState: 'live',
    stopped: false,
    listeners: [],
    addEventListener(type, fn) { this.listeners.push({ type, fn }); },
    stop() { this.stopped = true; this.readyState = 'ended'; },
  };
  const fakeStream = {
    getTracks: () => [track],
    getAudioTracks: () => [track],
  };
  const mockCtx = createMockAudioContext(48000);
  const states = [];
  const capturedFrames = [];

  const bridge = new WebAudioANABridge({
    audioContextFactory: () => mockCtx,
    mediaDevices: {
      async getUserMedia() { return fakeStream; },
    },
    onCaptureState(reqId, state, err) { states.push({ reqId, state, err }); },
    onCapturePCM(bytes, count) { capturedFrames.push({ bytes, count }); },
  });

  bridge.startCapture(7, 22050, 1104);
  await new Promise((r) => setTimeout(r, 20));

  assert.deepEqual(states, [{ reqId: 7, state: 1, err: '' }]);
  assert.equal(bridge.getStats().isCapturing, true);
  assert.equal(bridge.getStats().activeMicTracks, 1);

  // Feed 4096 input samples @ 48 kHz (~85 ms -> ~1881 samples @ 22.05 kHz -> 1 full 1104-sample frame)
  const tone = new Float32Array(4096);
  for (let i = 0; i < tone.length; i++) tone[i] = 0.5 * Math.sin((2 * Math.PI * 440 * i) / 48000);
  mockCtx.triggerInput(tone);
  assert.equal(capturedFrames.length, 1);
  assert.equal(capturedFrames[0].count, 1104);
  assert.equal(capturedFrames[0].bytes.byteLength, 2208);

  // Stop capture -> must release mic tracks and stop emitting frames
  bridge.stopCapture();
  assert.equal(track.stopped, true);
  assert.equal(bridge.getStats().isCapturing, false);
  assert.equal(bridge.getStats().activeMicTracks, 0);
  mockCtx.triggerInput(tone);
  assert.equal(capturedFrames.length, 1);

  // 2. Playback ring queue scheduling & stop
  assert.equal(bridge.startPlayback(22050), 0);
  const pcmA = float32ToInt16LE(new Float32Array(1104).fill(0.25));
  const pcmB = float32ToInt16LE(new Float32Array(1104).fill(-0.25));
  bridge.enqueuePlaybackPCM(pcmA, 22050);
  bridge.enqueuePlaybackPCM(pcmB, 22050);
  assert.equal(mockCtx._scheduled.length, 2);
  assert.ok(mockCtx._scheduled[1].startedAt > mockCtx._scheduled[0].startedAt);
  bridge.stopPlayback();
  assert.equal(mockCtx._scheduled[0].stopped, true);
  assert.equal(mockCtx._scheduled[1].stopped, true);

  // 3. Permission denied error surfacing
  const deniedStates = [];
  const deniedBridge = new WebAudioANABridge({
    audioContextFactory: () => createMockAudioContext(48000),
    mediaDevices: {
      async getUserMedia() {
        const err = new Error('Permission dismissed');
        err.name = 'NotAllowedError';
        throw err;
      },
    },
    onCaptureState(reqId, state, err) { deniedStates.push({ reqId, state, err }); },
  });
  deniedBridge.startCapture(11, 22050, 1104);
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(deniedStates.length, 1);
  assert.equal(deniedStates[0].reqId, 11);
  assert.equal(deniedStates[0].state, 0);
  assert.match(deniedStates[0].err, /permission denied/i);

  // 4. Cancellation while getUserMedia() is pending releases resolved tracks cleanly
  let resolveSlowMic;
  const slowTrack = {
    readyState: 'live',
    stopped: false,
    addEventListener() {},
    stop() { this.stopped = true; this.readyState = 'ended'; },
  };
  const cancelStates = [];
  const cancelBridge = new WebAudioANABridge({
    audioContextFactory: () => createMockAudioContext(48000),
    mediaDevices: {
      getUserMedia: () => new Promise((r) => { resolveSlowMic = r; }),
    },
    onCaptureState(reqId, state, err) { cancelStates.push({ reqId, state, err }); },
  });
  cancelBridge.startCapture(15, 22050, 1104);
  cancelBridge.stopCapture();
  resolveSlowMic({ getTracks: () => [slowTrack], getAudioTracks: () => [slowTrack] });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(slowTrack.stopped, true);
  assert.equal(cancelStates.length, 0);
});
