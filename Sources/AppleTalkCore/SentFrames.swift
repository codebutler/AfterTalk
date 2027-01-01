import Synchronization

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// The frames that a raw Ethernet device sent lately, to recognize their echo.
///
/// A device of the operating system can show a program its own frames: a BSD packet filter passes every
/// frame that leaves the interface to all its readers, the sender included, and a cable can reflect a
/// frame. AppleTalk over Ethernet has no rule for this case, because a station does not hear itself.
///
/// The hardware address alone does not identify an echo. Every program on a computer opens the interface
/// for itself and sends from the same address, so two of them (a router and a file server, for example)
/// would never hear each other. They are separate AppleTalk nodes, each with its own protocol address
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 2 pp. 2-5–2-8: AARP maps the protocol addresses of a station), so
/// their frames differ from this device's. AARP Probes are the exception: two programs that probe for the same
/// address send the same bytes. So every node has to start with a random address.
final class SentFrames: Sendable {
    /// Longer than a busy reader takes to get to the echo.
    static let window: Duration = .seconds(10)
    /// Limit on remembered frames, about 800 per second over ``window``. Under more load an echo is
    /// still read long before its entry goes.
    static let capacity = 8192

    private struct State {
        /// How many entries of `order` have this hash. Frames such as AARP Probes are sent repeatedly.
        var counts: [Int: Int] = [:]
        /// Oldest first, from `head` on.
        var order: [(hash: Int, sentAt: ContinuousClock.Instant)] = []
        var head = 0

        mutating func removeOldest() {
            let hash = order[head].hash
            head += 1
            if let count = counts[hash], count > 1 {
                counts[hash] = count - 1
            } else {
                counts[hash] = nil
            }
            if head > SentFrames.capacity {
                order.removeFirst(head)
                head = 0
            }
        }

        mutating func removeExpired(now: ContinuousClock.Instant) {
            while head < order.count, now - order[head].sentAt > SentFrames.window { removeOldest() }
        }
    }

    private let state = Mutex(State())

    /// Call before `frame` is sent, as its echo can arrive at once.
    func record(_ frame: Data, now: ContinuousClock.Instant = .now) {
        let hash = frame.hashValue
        state.withLock { state in
            state.removeExpired(now: now)
            if state.order.count - state.head >= Self.capacity { state.removeOldest() }
            state.order.append((hash, now))
            state.counts[hash, default: 0] += 1
        }
    }

    /// Whether `frame` is one that this device sent within ``window``.
    func contains(_ frame: Data, now: ContinuousClock.Instant = .now) -> Bool {
        let isEmpty = state.withLock { $0.order.count == $0.head }
        guard !isEmpty else { return false }
        let hash = frame.hashValue
        return state.withLock { state in
            state.removeExpired(now: now)
            return state.counts[hash] != nil
        }
    }
}
