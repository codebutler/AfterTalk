// TemporaryDirectory.swift
// TestSupport

public import Foundation

/// Creates an empty directory with a unique name. The caller removes it.
public func makeTempDir(_ label: String = "test") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("aftertalk-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // Code under test may report resolved paths, so start from one.
    return url.resolvingSymlinksInPath()
}
