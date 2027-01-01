// DarwinNetworkInterfaceMonitorTests.swift
// AppleTalkCoreTests

#if os(macOS)
@testable import AppleTalkCore
import Testing

@Suite("Watching the Mac's network interfaces")
struct DarwinNetworkInterfaceMonitorTests {
    /// The start runs on the monitor's own queue and can then hold its last reference.
    @Test("A monitor can go away while it is still starting")
    func releasedDuringStart() {
        for _ in 0..<200 {
            DarwinNetworkInterfaceMonitor {}.start()
        }
    }
}
#endif
