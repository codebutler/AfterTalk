// PrivateTemporaryFolderTests.swift
// UtilitiesTests

#if !os(WASI)

import Foundation
import Testing
import Utilities

@Suite("Private temporary folders")
struct PrivateTemporaryFolderTests {
    @Test("Only the owner can open the folder, and each call makes a new one")
    func permissions() throws {
        let folders = [try PrivateTemporaryFolder.make(prefix: "aftertalk-test-"), try PrivateTemporaryFolder.make(prefix: "aftertalk-test-")]
        defer { folders.forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(folders[0] != folders[1])
        for folder in folders {
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o700)
            #expect(folder.lastPathComponent.hasPrefix("aftertalk-test-"))
        }
    }
}

#endif
