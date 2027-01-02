// tcp.mjs
// Pure-JavaScript RFC 793 userspace TCP connection state machine supporting
// both passive listeners (inbound guest connections to 10.0.2.1:<port>) and
// active outbound connections (AfterTalk -> guest Macs 10.0.2.x:<port>),
// as well as raw-IPv4 MacIP peers and in-memory loopback pairs.
//
// Attribution: State machine adapted from Yore's `sdk/system/vnet/internal/wan/slirp.ts`
// (ported from v86 BSD-2-Clause, © 2012 The v86 contributors), upgraded here with:
// - Proper 32-bit unsigned modular sequence arithmetic (`seqDiff`) so random
//   Classic Mac Open Transport / MacTCP ISNs > 0x80000000 never underflow
// - Active outbound `connect()` + SYN/SYN-ACK retransmission timers
// - Clean support for both Ethernet-framed peers and MacIP raw-IPv4 peers.

import {
  GrowableRingbuffer,
  IPV4_HEADER_SIZE,
  IPV4_PROTO_TCP,
  MTU_DEFAULT,
  TCP_HEADER_SIZE,
  encodeIpv4Packet,
  formatIpv4,
} from './codecs.mjs';

export const TCP_STATE_CLOSED = 'closed';
export const TCP_STATE_SYN_RECEIVED = 'syn-received';
export const TCP_STATE_SYN_SENT = 'syn-sent';
export const TCP_STATE_ESTABLISHED = 'established';
export const TCP_STATE_FIN_WAIT_1 = 'fin-wait-1';
export const TCP_STATE_CLOSE_WAIT = 'close-wait';
export const TCP_STATE_FIN_WAIT_2 = 'fin-wait-2';
export const TCP_STATE_LAST_ACK = 'last-ack';
export const TCP_STATE_CLOSING = 'closing';

const EMPTY = new Uint8Array(0);

// Retransmission: the delay doubles from the first to the last value (RFC 1122 §4.2.2.15). Without
// any answer the connection ends after 7 repeats, about 75 seconds.
const RTO_FIRST_MS = 600;
const RTO_LAST_MS = 30_000;
const DATA_RETRIES = 7;
// Segments on their way at once. With two, a peer that acknowledges every second full segment, and a single
// one only after a delay (RFC 1122 §4.2.3.2), never keeps the sender waiting for that delay.
const SEGMENTS_IN_FLIGHT = 2;
// The segment size of a peer that announces none (RFC 1122 §4.2.2.6).
const DEFAULT_PEER_MSS = 536;
// How long a connection that this side has closed may wait for more data from the peer.
const FIN_WAIT_2_MS = 60_000;

/**
 * Signed 32-bit modular difference `(a - b) mod 2^32` (RFC 793 §3.3).
 * Positive if `a` is ahead of `b` in circular 32-bit sequence space.
 */
export function seqDiff(a, b) {
  return ((a >>> 0) - (b >>> 0)) | 0;
}

/**
 * Adds a non-negative delta to a 32-bit unsigned sequence number mod 2^32.
 */
export function seqAdd(a, delta) {
  return ((a >>> 0) + (delta >>> 0)) >>> 0;
}

/**
 * One terminated userspace TCP connection on the virtual router.
 */
export class VirtualTCPConnection {
  /**
   * @param {object} opts
   * @param {number} opts.id
   * @param {string} opts.tuple
   * @param {Uint8Array} opts.localIp 4-byte IPv4 (e.g. 10.0.2.1)
   * @param {number} opts.localPort
   * @param {Uint8Array} opts.remoteIp 4-byte IPv4
   * @param {number} opts.remotePort
   * @param {number} [opts.mtu=1500]
   * @param {(rawIpPacket: Uint8Array) => void} opts.emitIpv4
   * @param {(conn: VirtualTCPConnection) => void} opts.onRelease
   */
  constructor(opts) {
    this.id = opts.id;
    this.tuple = opts.tuple;
    this.localIp = opts.localIp.slice();
    this.localPort = opts.localPort;
    this.remoteIp = opts.remoteIp.slice();
    this.remotePort = opts.remotePort;
    this.remoteIpStr = formatIpv4(this.remoteIp);
    this.mtu = opts.mtu ?? MTU_DEFAULT;
    this.mss = Math.max(512, this.mtu - IPV4_HEADER_SIZE - TCP_HEADER_SIZE);
    this._emitIpv4 = opts.emitIpv4;
    this._onRelease = opts.onRelease;

    this.state = TCP_STATE_CLOSED;
    this.sendBuffer = new GrowableRingbuffer(4096, 0);
    /** The largest payload to send: the smaller of both announced sizes (RFC 1122 §4.2.2.6). */
    this.sendMss = Math.min(this.mss, DEFAULT_PEER_MSS);
    this.inActiveClose = false;
    this.delayedSendFin = false;
    this.delayedState = null;

    // 32-bit unsigned sequence numbers
    this.iss = ((Math.floor(Math.random() * 0x7fffffff) + 1000) >>> 0);
    this.sndUna = this.iss; // oldest unacknowledged sequence number
    this.sndNxt = this.iss; // next sequence number to send
    this.rcvNxt = 0;        // next expected sequence number from peer
    this.peerIss = null;    // sequence number of the SYN that opened a passive connection
    this.peerWindow = 65535;
    this.localWindow = 65535;
    /** Segments that the peer has not acknowledged, oldest first: `{ seq, data }`. */
    this.unacked = [];

    this.txBytes = 0;
    this.rxBytes = 0;

    // Retransmit timer (best-effort for SYN / unacked segments)
    this._rtoTimer = null;
    this._rtoRetries = 0;

    // Callbacks owned by host / WASI bridge
    this.onConnect = null;
    this.onData = null;
    this.onClose = null;
    // When set, the peer's FIN calls this instead of `onClose`, and the connection keeps sending until
    // `close()` (half-close, RFC 793 §3.5). `onClose` then follows when the connection has ended.
    this.onEnd = null;
    this._closeNotified = false;
  }

  get inFlightBytes() {
    return this.unacked.reduce((sum, segment) => sum + segment.data.byteLength, 0);
  }

  _usePeerMss(tcp) {
    const peerMss = tcp.options?.mss || DEFAULT_PEER_MSS;
    this.sendMss = Math.min(this.mss, peerMss);
  }

  /**
   * Active open: send SYN to remote guest `remoteIp:remotePort`.
   */
  connect() {
    this.state = TCP_STATE_SYN_SENT;
    this.sndUna = this.iss;
    this.sndNxt = seqAdd(this.iss, 1);
    this._sendSegment({
      syn: true,
      seq: this.iss,
      ackn: 0,
      options: { mss: this.mss },
    });
    this._armRetransmit(() => {
      if (this.state !== TCP_STATE_SYN_SENT) return;
      this._sendSegment({
        syn: true,
        seq: this.iss,
        ackn: 0,
        options: { mss: this.mss },
      });
    });
  }

  /**
   * Passive open: accept an incoming SYN from a remote peer and send SYN+ACK.
   * @param {object} tcp Parsed incoming SYN TCP header
   */
  accept(tcp) {
    this.peerIss = tcp.seq >>> 0;
    this.rcvNxt = seqAdd(tcp.seq, 1);
    this.peerWindow = tcp.winsize;
    this._usePeerMss(tcp);
    this.sndUna = this.iss;
    this.sndNxt = seqAdd(this.iss, 1);
    this.state = TCP_STATE_SYN_RECEIVED;

    this._sendSynAck();
    // Mark ready for upper layer immediately on SYN-ACK (same low-latency
    // contract as Yore/v86 so guests that send data right after ACK flow cleanly).
    this.state = TCP_STATE_ESTABLISHED;
  }

  _sendSynAck() {
    this._sendSegment({
      syn: true,
      ack: true,
      seq: this.iss,
      ackn: seqAdd(this.peerIss, 1),
      options: { mss: this.mss },
    });
  }

  /** Whether `tcp` is the SYN that opened this connection, sent again because its answer came late. */
  isRepeatedSyn(tcp) {
    return this.peerIss !== null && tcp.syn && !tcp.ack && seqDiff(tcp.seq, this.peerIss) === 0;
  }

  /**
   * Processes one incoming TCP segment belonging to this connection.
   * @param {object} tcp Parsed TCP header
   * @param {Uint8Array} [tcpData=EMPTY]
   */
  process(tcp, tcpData = EMPTY) {
    if (this.state === TCP_STATE_CLOSED) {
      this._sendSegment({
        rst: true,
        seq: tcp.ack ? tcp.ackn : 0,
        ackn: seqAdd(tcp.seq, (tcp.syn || tcp.fin ? 1 : 0) + tcpData.byteLength),
        ack: !tcp.ack,
      });
      return;
    }

    if (tcp.rst) {
      this._clearRetransmit();
      this._finish(true);
      return;
    }

    // A window of 0 is an answer too: the peer is alive and its application has stopped reading. An old
    // segment that arrives late must not change the window (RFC 793 §3.9).
    const windowWasClosed = this.peerWindow === 0;
    if (!tcp.ack || this.state === TCP_STATE_SYN_SENT || seqDiff(tcp.ackn, this.sndUna) >= 0) {
      this.peerWindow = tcp.winsize;
    }

    // Active-open handshake completion: SYN_SENT + SYN+ACK -> ESTABLISHED
    if (this.state === TCP_STATE_SYN_SENT) {
      if (tcp.syn && tcp.ack && seqDiff(tcp.ackn, this.sndNxt) === 0) {
        this._clearRetransmit();
        this.sndUna = tcp.ackn >>> 0;
        this.rcvNxt = seqAdd(tcp.seq, 1);
        this._usePeerMss(tcp);
        this.state = TCP_STATE_ESTABLISHED;
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        this.onConnect?.(true);
        this._pump();
        return;
      }
      return;
    }

    // A repeated SYN gets the same answer as the first until the peer has acknowledged that, and then
    // only an ACK (RFC 793 §3.4 and §3.9).
    if (tcp.syn) {
      if (this.isRepeatedSyn(tcp) && this.sndUna === this.iss) this._sendSynAck();
      else this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
      return;
    }

    // Process ACK progression using modular 32-bit sequence arithmetic
    if (tcp.ack) {
      const ackDelta = seqDiff(tcp.ackn, this.sndUna);
      const maxAckable = seqDiff(this.sndNxt, this.sndUna);
      if (ackDelta > 0 && ackDelta <= maxAckable) {
        this.sndUna = tcp.ackn >>> 0;
        this._dropAcknowledged();
        if (this.unacked.length === 0) this._clearRetransmit();
        else this._armDataRetransmit(); // The timer is for the oldest segment (RFC 6298 §5.3).
      }
      if (this.unacked.length > 0) {
        // The connection lives as long as the peer acknowledges, even with a closed window
        // (RFC 1122 §4.2.2.17).
        this._rtoRetries = 0;
        if (windowWasClosed && this.peerWindow > 0) {
          // The window has opened: repeat what the peer had to refuse, without waiting for the timer.
          this._sendUnacked();
          this._armDataRetransmit();
        }
      }

      if (this.state === TCP_STATE_SYN_RECEIVED) {
        this.state = TCP_STATE_ESTABLISHED;
      } else if (this.state === TCP_STATE_FIN_WAIT_1 && seqDiff(this.sndUna, this.sndNxt) === 0) {
        this._clearRetransmit();
        if (!tcp.fin) {
          this.state = TCP_STATE_FIN_WAIT_2;
          this._armFinWait2();
        }
      } else if (
        (this.state === TCP_STATE_CLOSING || this.state === TCP_STATE_LAST_ACK) &&
        seqDiff(this.sndUna, this.sndNxt) === 0
      ) {
        this._clearRetransmit();
        this._finish(false);
        return;
      }

      // Send deferred FIN once queued data is fully acknowledged
      if (this.delayedSendFin && this.sendBuffer.length === 0 && this.unacked.length === 0) {
        this.delayedSendFin = false;
        this._sendFin(this.delayedState);
      }
    }

    // Deliver in-order payload
    if (tcpData.byteLength > 0) {
      if (this.state === TCP_STATE_FIN_WAIT_2) this._armFinWait2();
      const delta = seqDiff(tcp.seq, this.rcvNxt);
      if (delta === 0) {
        this.rcvNxt = seqAdd(this.rcvNxt, tcpData.byteLength);
        this.rxBytes += tcpData.byteLength;
        const copy = tcpData.slice();
        if (!tcp.fin) {
          this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        }
        this.onData?.(copy);
      } else if (delta < 0 && delta + tcpData.byteLength > 0) {
        // Partially overlapping retransmit: deliver only new tail bytes
        const skip = -delta;
        const fresh = tcpData.subarray(skip).slice();
        this.rcvNxt = seqAdd(this.rcvNxt, fresh.byteLength);
        this.rxBytes += fresh.byteLength;
        if (!tcp.fin) {
          this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        }
        this.onData?.(fresh);
      } else {
        // Out-of-order or keep-alive: send duplicate ACK with current rcvNxt
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        this._pump();
        return;
      }
    }

    // Handle peer FIN
    if (tcp.fin) {
      const finEnd = seqAdd(tcp.seq, tcpData.byteLength);
      if (seqDiff(finEnd, this.rcvNxt) !== 0) {
        // Repeated, or data before it is still missing: only acknowledge what has arrived.
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        return;
      }
      this.rcvNxt = seqAdd(this.rcvNxt, 1);
      if (this.state === TCP_STATE_ESTABLISHED || this.state === TCP_STATE_SYN_RECEIVED) {
        this.state = TCP_STATE_CLOSE_WAIT;
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        if (this.onEnd) this.onEnd();
        else this._notifyClose(false);
        // If upper layer already closed or doesn't keep half-open, let close() finish.
      } else if (this.state === TCP_STATE_FIN_WAIT_1) {
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        if (seqDiff(this.sndUna, this.sndNxt) === 0) {
          this._finish(false);
          return;
        }
        this.state = TCP_STATE_CLOSING;
      } else if (this.state === TCP_STATE_FIN_WAIT_2) {
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        this._finish(false);
        return;
      } else {
        this._sendSegment({ ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
        this._finish(false);
        return;
      }
    }

    this._pump();
  }

  /**
   * Queues application bytes for transmission over TCP.
   * @param {Uint8Array} data
   */
  write(data) {
    if (this.inActiveClose || this.state === TCP_STATE_CLOSED) return;
    if (!(data instanceof Uint8Array) || data.byteLength === 0) return;
    this.sendBuffer.write(data);
    this._pump();
  }

  /**
   * Initiates graceful TCP FIN teardown.
   */
  close() {
    if (this.inActiveClose || this.state === TCP_STATE_CLOSED) return;
    this.inActiveClose = true;

    let nextState;
    if (this.state === TCP_STATE_ESTABLISHED || this.state === TCP_STATE_SYN_RECEIVED) {
      nextState = TCP_STATE_FIN_WAIT_1;
    } else if (this.state === TCP_STATE_CLOSE_WAIT) {
      nextState = TCP_STATE_LAST_ACK;
    } else if (this.state === TCP_STATE_SYN_SENT) {
      this._clearRetransmit();
      this._finish(false);
      return;
    } else {
      this._finish(false);
      return;
    }

    if (this.sendBuffer.length > 0 || this.unacked.length > 0) {
      this.delayedSendFin = true;
      this.delayedState = nextState;
      this._pump();
    } else {
      this._sendFin(nextState);
    }
  }

  /** Sends FIN, and repeats it once before giving up on a peer that never acknowledges it. */
  _sendFin(nextState) {
    this.state = nextState;
    const finSeq = this.sndNxt;
    this.sndNxt = seqAdd(this.sndNxt, 1);
    const send = () => this._sendSegment({ fin: true, ack: true, seq: finSeq, ackn: this.rcvNxt });
    send();
    this._armRetransmit(send, { delayMs: 1500, maxRetries: 1, onGiveUp: () => this._finish(false) });
  }

  /** Ends a connection whose peer never sends its own FIN. */
  _armFinWait2() {
    this._armRetransmit(() => {}, {
      delayMs: FIN_WAIT_2_MS, maxRetries: 0, onGiveUp: () => this._finish(false),
    });
  }

  /**
   * Aborts the connection immediately with a TCP RST.
   */
  abort() {
    this._clearRetransmit();
    if (this.state !== TCP_STATE_CLOSED) {
      this._sendSegment({ rst: true, ack: true, seq: this.sndNxt, ackn: this.rcvNxt });
    }
    this._finish(true);
  }

  _pump() {
    if (this.state !== TCP_STATE_ESTABLISHED && this.state !== TCP_STATE_CLOSE_WAIT) return;
    while (this.sendBuffer.length > 0 && this.unacked.length < SEGMENTS_IN_FLIGHT) {
      const isOnly = this.unacked.length === 0;
      const room = this.peerWindow - this.inFlightBytes;
      const size = Math.min(this.sendMss, this.sendBuffer.length);
      // A second segment goes out only whole. Filling a small window with pieces would keep all later
      // segments small (RFC 1122 §4.2.3.4).
      if (!isOnly && room < size) return;

      // With a closed window, a probe of one byte asks the peer again until it opens (RFC 793 §3.7,
      // RFC 1122 §4.2.2.17). It is an ordinary segment that the peer refuses, so the retransmission
      // timer repeats it.
      const data = new Uint8Array(Math.min(size, Math.max(1, room)));
      this.sendBuffer.peek(data);
      this.sendBuffer.remove(data.byteLength);
      const segment = { seq: this.sndNxt, data };
      this.sndNxt = seqAdd(this.sndNxt, data.byteLength);
      this.txBytes += data.byteLength;
      this.unacked.push(segment);

      if (isOnly) this._armDataRetransmit();
      // The first probe waits, since a window that has just closed often opens again soon.
      if (this.peerWindow === 0) return;
      this._sendData(segment);
    }
  }

  _dropAcknowledged() {
    while (this.unacked.length > 0) {
      const [segment] = this.unacked;
      const acked = seqDiff(this.sndUna, segment.seq);
      if (acked <= 0) return;
      if (acked < segment.data.byteLength) {
        segment.seq = this.sndUna;
        segment.data = segment.data.subarray(acked);
        return;
      }
      this.unacked.shift();
    }
  }

  /** Repeats everything on its way: a peer may have thrown away what came after a lost segment. */
  _sendUnacked() {
    for (const segment of [...this.unacked]) this._sendData(segment);
  }

  _sendData({ seq, data }) {
    if (this.state === TCP_STATE_CLOSED) return;
    this._sendSegment({ ack: true, psh: true, seq, ackn: this.rcvNxt, data });
  }

  _armDataRetransmit() {
    this._armRetransmit(() => this._sendUnacked(), {
      backoff: true,
      maxRetries: DATA_RETRIES,
      // Tell a peer that is still there that the rest will not come.
      onGiveUp: () => this.abort(),
    });
  }

  _sendSegment(opts) {
    const pkt = encodeIpv4Packet({
      ipv4: {
        proto: IPV4_PROTO_TCP,
        src: this.localIp,
        dest: this.remoteIp,
      },
      tcp: {
        sport: this.localPort,
        dport: this.remotePort,
        seq: opts.seq >>> 0,
        ackn: (opts.ackn ?? this.rcvNxt) >>> 0,
        winsize: this.localWindow,
        fin: Boolean(opts.fin),
        syn: Boolean(opts.syn),
        rst: Boolean(opts.rst),
        psh: Boolean(opts.psh),
        ack: Boolean(opts.ack),
        options: opts.options,
      },
      tcpData: opts.data ?? EMPTY,
    });
    this._emitIpv4(pkt);
  }

  /**
   * Calls `fn` after `delayMs`, up to `maxRetries` times, and then `onGiveUp`.
   */
  _armRetransmit(fn, {
    delayMs = RTO_FIRST_MS,
    maxRetries = 4,
    backoff = false,
    onGiveUp = () => {
      if (this.state === TCP_STATE_SYN_SENT) this.onConnect?.(false);
      this._finish(true);
    },
  } = {}) {
    this._clearRetransmit();
    this._rtoRetries = 0;
    let delay = delayMs;
    const schedule = () => {
      this._rtoTimer = setTimeout(() => {
        this._rtoTimer = null;
        if (this.state === TCP_STATE_CLOSED) return;
        this._rtoRetries++;
        if (this._rtoRetries > maxRetries) {
          onGiveUp();
          return;
        }
        fn();
        if (backoff) delay = Math.min(delay * 2, RTO_LAST_MS);
        schedule();
      }, delay);
    };
    schedule();
  }

  _clearRetransmit() {
    if (this._rtoTimer !== null) {
      clearTimeout(this._rtoTimer);
      this._rtoTimer = null;
    }
  }

  _notifyClose(isError) {
    if (this._closeNotified) return;
    this._closeNotified = true;
    this.onClose?.(isError);
  }

  _finish(isError) {
    this._clearRetransmit();
    if (this.state === TCP_STATE_CLOSED) return;
    this.state = TCP_STATE_CLOSED;
    this.sendBuffer.clear();
    this.unacked = [];
    this._onRelease?.(this);
    this._notifyClose(isError);
  }
}

/**
 * In-memory direct loopback TCP connection pair (for `10.0.2.1:<port>` or
 * `127.0.0.1:<port>` self-connections between AfterTalk host services and clients).
 */
export class LoopbackTCPConnection {
  constructor(id, localPort, remoteIpStr, remotePort, onRelease) {
    this.id = id;
    this.localPort = localPort;
    this.remoteIpStr = remoteIpStr;
    this.remotePort = remotePort;
    this.state = TCP_STATE_ESTABLISHED;
    this.peer = null;
    this.txBytes = 0;
    this.rxBytes = 0;
    this.onConnect = null;
    this.onData = null;
    this.onClose = null;
    this._closed = false;
    this._onRelease = onRelease;
  }

  write(data) {
    if (this._closed || !this.peer || this.peer._closed) return;
    if (!(data instanceof Uint8Array) || data.byteLength === 0) return;
    const copy = data.slice();
    this.txBytes += copy.byteLength;
    const peer = this.peer;
    queueMicrotask(() => {
      if (peer._closed) return;
      peer.rxBytes += copy.byteLength;
      peer.onData?.(copy);
    });
  }

  close() {
    if (this._closed) return;
    this._closed = true;
    this.state = TCP_STATE_CLOSED;
    const peer = this.peer;
    this._onRelease?.(this);
    queueMicrotask(() => {
      this.onClose?.(false);
      if (peer && !peer._closed) {
        peer._closed = true;
        peer.state = TCP_STATE_CLOSED;
        peer._onRelease?.(peer);
        peer.onClose?.(false);
      }
    });
  }

  abort() {
    this.close();
  }
}
