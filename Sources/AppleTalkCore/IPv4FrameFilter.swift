// IPv4FrameFilter.swift
// AppleTalkCore

/// The filter program for a raw Ethernet device that receives for a few IPv4 addresses, as MacIP does when its
/// Macs have addresses of the local network.
///
/// The kernel runs it for every frame, so that this program is not woken for the host's own traffic. It is
/// classic BPF, which macOS (`bpf(4)`, `BIOCSETF`) and Linux (`SO_ATTACH_FILTER`, `socket(7)`) both take, as
/// described by McCanne and Jacobson, "The BSD Packet Filter", USENIX Winter 1993, section 3.
///
/// It accepts untagged Ethernet II frames (RFC 894) with:
/// - ARP (EtherType 0x0806, RFC 826),
/// - IPv4 (0x0800) to one of the addresses,
/// - IPv4 UDP to port 68, where DHCP answers arrive (RFC 2131 section 4.1), whatever address they are sent to.
public struct IPv4FrameFilter: Equatable, Sendable {
    /// One classic BPF instruction (`struct bpf_insn` on macOS, `struct sock_filter` on Linux).
    public struct Instruction: Equatable, Sendable {
        public let code: UInt16
        /// How many instructions to skip when the comparison is true, and when it is false.
        public let ifTrue: UInt8, ifFalse: UInt8
        public let operand: UInt32
    }

    /// More addresses than this would need longer jumps than one byte can say.
    public static let maxAddresses = 200

    public let instructions: [Instruction]

    /// - Parameter addresses: In host byte order. Only the first ``maxAddresses`` are used.
    public init(addresses: some Sequence<UInt32>) {
        // Class, size and mode, from <net/bpf.h> and <linux/filter.h>, which agree.
        let loadWord: UInt16 = 0x20, loadHalf: UInt16 = 0x28, loadByte: UInt16 = 0x30
        let loadHalfAtX: UInt16 = 0x48, loadHeaderLengthToX: UInt16 = 0xB1
        let jumpIfEqual: UInt16 = 0x15, jumpIfAnyBit: UInt16 = 0x45, finish: UInt16 = 0x06
        func step(_ code: UInt16, _ operand: UInt32, _ ifTrue: Int = 0, _ ifFalse: Int = 0) -> Instruction {
            Instruction(code: code, ifTrue: UInt8(ifTrue), ifFalse: UInt8(ifFalse), operand: operand)
        }

        let addresses = Array(Set(addresses)).sorted().prefix(Self.maxAddresses)
        // Where the program ends: 11 steps come before the addresses, and "accept" follows "drop".
        let first = 11, drop = first + addresses.count, accept = drop + 1
        func from(_ position: Int, to target: Int) -> Int { target - position - 1 }

        var program = [
            step(loadHalf, 12), // EtherType
            step(jumpIfEqual, 0x0806, from(1, to: accept)),
            step(jumpIfEqual, 0x0800, 0, from(2, to: drop)),
            step(loadByte, 23), // protocol
            step(jumpIfEqual, 17, 0, from(4, to: 10)),
            step(loadHalf, 20), // flags and fragment offset: only the first fragment has the ports
            step(jumpIfAnyBit, 0x1FFF, from(6, to: 10)),
            step(loadHeaderLengthToX, 14),
            step(loadHalfAtX, 16), // UDP destination port, after the Ethernet and IP headers
            step(jumpIfEqual, 68, from(9, to: accept)),
            step(loadWord, 30), // destination address
        ]
        for (index, address) in addresses.enumerated() {
            program.append(step(jumpIfEqual, address, from(first + index, to: accept)))
        }
        program.append(step(finish, 0))
        program.append(step(finish, UInt32.max))
        instructions = program
    }
}

/// A raw Ethernet device that can be limited to an ``IPv4FrameFilter``.
public protocol IPv4FilteringDevice: RawFrameDevice {
    /// Receive only what `filter` accepts, instead of what the last one did.
    func setFilter(_ filter: IPv4FrameFilter) throws
}
