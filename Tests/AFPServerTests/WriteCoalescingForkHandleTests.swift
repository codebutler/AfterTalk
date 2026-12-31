import AFPProtocol
import Foundation
import TestSupport
import Testing
@testable import AFPServer

@Suite("Joining small writes")
struct WriteCoalescingForkHandleTests {
    /// A fork in memory that remembers the writes it got.
    private actor MemoryFork: ForkHandle {
        private(set) var content = Data()
        private(set) var writes: [Int] = []
        private(set) var isClosed = false
        var fails = false

        func failWrites(_ value: Bool) { fails = value }
        func read(offset: Int64, length: Int32) -> Data {
            Data(content.dropFirst(Int(offset)).prefix(Int(length)))
        }
        func write(offset: Int64, data: Data) throws -> Int64 {
            if fails { throw AFPVolumeError(.diskFull) }
            let end = Int(offset) + data.count
            if content.count < end { content.append(Data(count: end - content.count)) }
            content.replaceSubrange(Int(offset)..<end, with: data)
            writes.append(data.count)
            return Int64(end)
        }
        func getLength() -> Int64 { Int64(content.count) }
        func setLength(_ length: Int64) { content = Data(content.prefix(Int(length))) }
        func close() { isClosed = true }
    }

    @Test("Consecutive writes arrive as one, before anything else looks at the fork")
    func joins() async throws {
        let memory = MemoryFork(), fork = WriteCoalescingForkHandle(memory, idleTime: .seconds(3600))
        for index in 0..<100 {
            let end = try await fork.write(offset: Int64(index * 10), data: Data(repeating: UInt8(index), count: 10))
            #expect(end == Int64(index * 10 + 10))
        }
        #expect(await memory.writes.isEmpty)
        #expect(try await fork.getLength() == 1000)
        #expect(await memory.writes == [1000])
        // A write elsewhere sends the earlier one first.
        _ = try await fork.write(offset: 1000, data: Data([1]))
        _ = try await fork.write(offset: 0, data: Data([2]))
        #expect(await memory.writes == [1000, 1])
        #expect(try await fork.read(offset: 0, length: 1) == Data([2]))
        _ = try await fork.write(offset: 5, data: Data([3]))
        try await fork.close()
        #expect(await memory.isClosed)
        #expect(await memory.content.count == 1001)
        #expect(await memory.content[5] == 3)
    }

    @Test("A full buffer and a pause are written without a further call")
    func writesByItself() async throws {
        let memory = MemoryFork(), fork = WriteCoalescingForkHandle(memory, idleTime: .milliseconds(20))
        _ = try await fork.write(offset: 0, data: Data(count: WriteCoalescingForkHandle.capacity))
        #expect(await memory.writes == [WriteCoalescingForkHandle.capacity])
        _ = try await fork.write(offset: 0, data: Data([1, 2]))
        #expect(await eventually { await memory.writes.count == 2 })
    }

    @Test("An offset at the end of the number range is refused")
    func offsetOverflow() async throws {
        let fork = WriteCoalescingForkHandle(MemoryFork(), idleTime: .seconds(3600))
        for offset: Int64 in [.max, .max - 1, -1] {
            await #expect(throws: AFPVolumeError.self) { try await fork.write(offset: offset, data: Data([1, 2])) }
        }
        #expect(try await fork.write(offset: 0, data: Data([1])) == 1)
    }

    @Test("Flushing the volume writes out all its open forks, also after one failed")
    func volumeFlush() async throws {
        let full = MemoryFork(), memory = MemoryFork()
        var forks = WriteCoalescingForks()
        let first = forks.open(full), second = forks.open(memory)
        await full.failWrites(true)
        for fork in [first, second] { _ = try await fork.write(offset: 0, data: Data([1])) }
        await #expect(throws: AFPVolumeError.self) { try await forks.writePending() }
        #expect(await memory.writes == [1])
        // Nothing is lost: the same bytes go out once there is room again, before later ones.
        await #expect(throws: AFPVolumeError.self) { try await first.write(offset: 1, data: Data([2])) }
        await full.failWrites(false)
        _ = try await first.write(offset: 1, data: Data([2]))
        try await forks.writePending()
        #expect(await full.content == Data([1, 2]))
        try await first.close()
        try await second.close()
    }

    @Test("A write that was refused is not saved later", arguments: [1, WriteCoalescingForkHandle.capacity])
    func refusedWrite(size: Int) async throws {
        let memory = MemoryFork(), fork = WriteCoalescingForkHandle(memory, idleTime: .seconds(3600))
        let accepted = Data(repeating: 1, count: WriteCoalescingForkHandle.capacity - 1)
        _ = try await fork.write(offset: 0, data: accepted)
        _ = try await fork.write(offset: Int64(accepted.count), data: Data([1]))
        await memory.failWrites(true)
        await #expect(throws: AFPVolumeError.self) {
            try await fork.write(offset: Int64(WriteCoalescingForkHandle.capacity), data: Data(repeating: 2, count: size))
        }
        await memory.failWrites(false)
        try await fork.close()
        #expect(await memory.content == accepted + [1])
    }

    @Test("A delayed write that fails is reported")
    func reportsFailure() async throws {
        let memory = MemoryFork(), fork = WriteCoalescingForkHandle(memory, idleTime: .seconds(3600))
        await memory.failWrites(true)
        _ = try await fork.write(offset: 0, data: Data([1]))
        await #expect(throws: AFPVolumeError.self) { try await fork.close() }
        #expect(await memory.isClosed)
    }
}
