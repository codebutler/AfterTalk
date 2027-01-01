// SubprocessRunnerTests.swift
// UtilitiesTests
//
// Host programs that behave, hang, flood their output or do not exist.

#if !os(WASI)
import Foundation
import Testing
import Utilities

@Suite("Subprocess runner", .timeLimit(.minutes(1)))
struct SubprocessRunnerTests {
    private func shell(_ script: String, _ limits: SubprocessRunner.Limits = .init()) async -> SubprocessRunner.Result {
        await SubprocessRunner.runAsync(executablePath: "/bin/sh", arguments: ["-c", script], limits: limits)
    }

    @Test("Returns the status and both outputs")
    func output() async {
        let good = await shell("echo hello; echo oops >&2", .init(timeout: nil))
        #expect(good.succeeded)
        #expect(good.stdout == Data("hello\n".utf8))
        #expect(good.stderr == Data("oops\n".utf8))

        let bad = await shell("exit 3")
        #expect(!bad.succeeded)
        #expect(bad.status == 3 && bad.stopReason == nil)
    }

    @Test("A helper left running does not hide the program's exit")
    func leftoverHelper() async {
        let start = ContinuousClock.now
        let result = await shell("sleep 55 & exit 3", .init(timeout: nil))
        #expect(result.status == 3 && result.stopReason == nil)
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test("A program that fills the error pipe still finishes")
    func largeErrorOutput() async {
        let result = await shell("head -c 1000000 /dev/zero >&2; echo done")
        #expect(result.succeeded)
        #expect(result.stderr.count == 1_000_000)
        #expect(result.stdout == Data("done\n".utf8))
    }

    @Test("A program that hangs is stopped at the deadline")
    func timeout() async {
        let result = await shell("sleep 50", .init(timeout: 0.5))
        #expect(!result.succeeded)
        #expect(result.stopReason == .timedOut)
    }

    @Test("A program that writes too much is stopped")
    func outputLimit() async {
        let result = await shell("while :; do echo xxxxxxxxxxxxxxxx; done", .init(timeout: 30, maxOutputBytes: 10_000))
        #expect(!result.succeeded)
        #expect(result.stopReason == .outputTooLarge)
        #expect(result.stdout.count <= 10_000)
    }

    @Test("Huge sparse output files stop the program instead of overflowing the size sum")
    func sparseOutputOverflow() throws {
        // tmpfs on Linux allows sparse files near 2^63 bytes; ext4 stops at 16 TiB, and the macOS CI volume refuses them.
        let base = FileManager.default.fileExists(atPath: "/dev/shm") ? "/dev/shm" : NSTemporaryDirectory()
        let output = (base as NSString).appendingPathComponent("aftertalk-sparse-\(UUID().uuidString)")
        let scratch = output + "-scratch"
        try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: output)
            try? FileManager.default.removeItem(atPath: scratch)
        }
        // Sparse files as Ghostscript could leave them: each reports 2^62 bytes and uses no disk.
        // A file system that refuses that size cannot overflow the sum, so there is nothing to check.
        for file in [output + "/page-000001.png", output + "/page-000002.png", scratch + "/tmp"] {
            guard FileManager.default.createFile(atPath: file, contents: nil),
                  let handle = FileHandle(forWritingAtPath: file) else { return }
            defer { try? handle.close() }
            do {
                try handle.truncate(atOffset: 1 << 62)
            } catch {
                return
            }
        }
        let result = SubprocessRunner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "exec sleep 50"],
            limits: .init(timeout: 30),
            outputPath: output,
            scratchPath: scratch
        )
        #expect(!result.succeeded)
        #expect(result.stopReason == .outputTooLarge)
    }

    @Test("Cancelling the task stops the program")
    func cancellation() async throws {
        let start = ContinuousClock.now
        let task = Task { await shell("sleep 50") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        #expect(await task.value.stopReason == .cancelled)
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test("A program that cannot start reports why")
    func launchFailure() async {
        let result = await SubprocessRunner.runAsync(executablePath: "/nonexistent/tool", arguments: [])
        #expect(!result.succeeded)
        #expect(result.status == -1 && result.stopReason == nil)
        #expect(!result.stderr.isEmpty)
    }
}
#endif
