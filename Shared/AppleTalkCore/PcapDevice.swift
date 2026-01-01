import Foundation
import Darwin

final class PcapDevice {
    enum PcapError: Swift.Error {
        case openFailed(String)
        case readFailed(String)
        case notOpen
    }

    private var handle: OpaquePointer?
    private var dataLink: Int32 = 0

    init(interfaceName: String, snaplen: Int32 = 4096, timeoutMs: Int32 = 200, filter: String? = nil) throws {
        var errbuf = [CChar](repeating: 0, count: 256)
        let handle: OpaquePointer?
        if interfaceName.lowercased().hasPrefix("pktap") {
            guard let created = pcap_create(interfaceName, &errbuf) else {
                let bytes = errbuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let message = String(bytes: bytes, encoding: .utf8) ?? ""
                throw PcapError.openFailed(message.isEmpty ? "pcap_create failed" : message)
            }
            _ = pcap_set_snaplen(created, snaplen)
            _ = pcap_set_timeout(created, timeoutMs)
            _ = pcap_set_promisc(created, 0)
            _ = pcap_set_want_pktap(created, 1)
            let activated = pcap_activate(created)
            if activated != 0 {
                let message = String(cString: pcap_geterr(created))
                pcap_close(created)
                throw PcapError.openFailed(message.isEmpty ? "pcap_activate failed" : message)
            }
            handle = created
        } else {
            handle = pcap_open_live(interfaceName, snaplen, 0, timeoutMs, &errbuf)
        }
        guard let handle else {
            let bytes = errbuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let message = String(bytes: bytes, encoding: .utf8) ?? ""
            throw PcapError.openFailed(message.isEmpty ? "pcap_open_live failed" : message)
        }
        if let filter, !filter.isEmpty {
            var program = bpf_program()
            let compileResult = pcap_compile(handle, &program, filter, 1, PCAP_NETMASK_UNKNOWN)
            if compileResult == 0 {
                _ = pcap_setfilter(handle, &program)
                pcap_freecode(&program)
            }
        }
        if pcap_datalink(handle) == DLT_PKTAP {
            let headerType: UInt32 = 1
            _ = pcap_set_pktap_hdr_v2(handle, headerType)
        } else if interfaceName.lowercased().hasPrefix("pktap") {
            _ = pcap_set_datalink(handle, DLT_PKTAP)
        }
        dataLink = pcap_datalink(handle)
        self.handle = handle
    }

    deinit {
        close()
    }

    func close() {
        if let handle {
            pcap_close(handle)
            self.handle = nil
        }
    }

    func readPacket() throws -> Data? {
        guard let handle else {
            throw PcapError.notOpen
        }
        var headerPointer: UnsafePointer<pcap_pkthdr>?
        var dataPointer: UnsafePointer<UInt8>?
        let result = pcap_next_ex(handle, &headerPointer, &dataPointer)
        if result == 0 {
            return nil
        }
        if result < 0 {
            let message = String(cString: pcap_geterr(handle))
            throw PcapError.readFailed(message)
        }
        guard let header = headerPointer, let data = dataPointer else {
            return nil
        }
        let packet = Data(bytes: data, count: Int(header.pointee.caplen))
        if dataLink == DLT_PKTAP {
            return stripPktapHeader(from: packet)
        }
        return packet
    }

    private func stripPktapHeader(from packet: Data) -> Data? {
        guard packet.count >= 4 else { return nil }
        let length = UInt32(packet[0]) |
            (UInt32(packet[1]) << 8) |
            (UInt32(packet[2]) << 16) |
            (UInt32(packet[3]) << 24)
        let headerLength = Int(length)
        guard headerLength > 0, headerLength < packet.count else {
            return nil
        }
        return packet.subdata(in: headerLength..<packet.count)
    }
}

@_silgen_name("pcap_open_live")
private func pcap_open_live(
    _ device: UnsafePointer<CChar>,
    _ snaplen: Int32,
    _ promisc: Int32,
    _ to_ms: Int32,
    _ errbuf: UnsafeMutablePointer<CChar>
) -> OpaquePointer?

@_silgen_name("pcap_next_ex")
private func pcap_next_ex(
    _ p: OpaquePointer,
    _ pkt_header: UnsafeMutablePointer<UnsafePointer<pcap_pkthdr>?>,
    _ pkt_data: UnsafeMutablePointer<UnsafePointer<UInt8>?>
) -> Int32

@_silgen_name("pcap_close")
private func pcap_close(_ p: OpaquePointer)

@_silgen_name("pcap_geterr")
private func pcap_geterr(_ p: OpaquePointer) -> UnsafePointer<CChar>

@_silgen_name("pcap_create")
private func pcap_create(
    _ device: UnsafePointer<CChar>,
    _ errbuf: UnsafeMutablePointer<CChar>
) -> OpaquePointer?

@_silgen_name("pcap_set_snaplen")
private func pcap_set_snaplen(_ p: OpaquePointer, _ snaplen: Int32) -> Int32

@_silgen_name("pcap_set_promisc")
private func pcap_set_promisc(_ p: OpaquePointer, _ promisc: Int32) -> Int32

@_silgen_name("pcap_set_timeout")
private func pcap_set_timeout(_ p: OpaquePointer, _ to_ms: Int32) -> Int32

@_silgen_name("pcap_set_want_pktap")
private func pcap_set_want_pktap(_ p: OpaquePointer, _ want: Int32) -> Int32

@_silgen_name("pcap_activate")
private func pcap_activate(_ p: OpaquePointer) -> Int32

struct pcap_pkthdr {
    var ts: timeval
    var caplen: UInt32
    var len: UInt32
}

struct bpf_program {
    var bf_len: UInt32 = 0
    var bf_insns: UnsafeMutablePointer<bpf_insn>?
}

struct bpf_insn {
    var code: UInt16 = 0
    var jt: UInt8 = 0
    var jf: UInt8 = 0
    var k: UInt32 = 0
}

private let PCAP_NETMASK_UNKNOWN: UInt32 = 0xFFFFFFFF

@_silgen_name("pcap_compile")
private func pcap_compile(
    _ p: OpaquePointer,
    _ fp: UnsafeMutablePointer<bpf_program>,
    _ str: UnsafePointer<CChar>,
    _ optimize: Int32,
    _ netmask: UInt32
) -> Int32

@_silgen_name("pcap_setfilter")
private func pcap_setfilter(_ p: OpaquePointer, _ fp: UnsafeMutablePointer<bpf_program>) -> Int32

@_silgen_name("pcap_freecode")
private func pcap_freecode(_ fp: UnsafeMutablePointer<bpf_program>)

@_silgen_name("pcap_datalink")
private func pcap_datalink(_ p: OpaquePointer) -> Int32

@_silgen_name("pcap_set_pktap_hdr_v2")
private func pcap_set_pktap_hdr_v2(_ p: OpaquePointer, _ hdr_type: UInt32) -> Int32

@_silgen_name("pcap_set_datalink")
private func pcap_set_datalink(_ p: OpaquePointer, _ dlt: Int32) -> Int32

private let DLT_PKTAP: Int32 = 149
