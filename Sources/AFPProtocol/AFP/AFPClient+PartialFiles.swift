// AFPClient+PartialFiles.swift
// AFPProtocol
//
// Makes sure that an upload which fails or is cancelled leaves no half file on the server.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension AFPClient {
    /// Creates a file that an upload fills next. The request runs to its end even when the upload is cancelled, so
    /// that a file the server did create is always known and removed again.
    public nonisolated func createFileToFill(volumeID: UInt16, directoryID: UInt32, name: String) async throws {
        try await finishAfterCancel {
            try await self.createFile(volumeID: volumeID, directoryID: directoryID, name: name)
        } late: {
            try? await self.delete(volumeID: volumeID, directoryID: directoryID, path: name)
        }
    }

    /// Deletes a file that an upload created but could not finish. Works in a cancelled task too.
    public nonisolated func removePartialFile(volumeID: UInt16, directoryID: UInt32, name: String) async {
        try? await finishAfterCancel {
            func fileID() async throws -> UInt32 {
                try await self.getFileDirParams(volumeID: volumeID, directoryID: directoryID, path: name).nodeID
            }
            var busyFile: UInt32?
            for _ in 0..<10 {
                do {
                    // Someone else may have given the name to another file by now.
                    if let busyFile, try await fileID() != busyFile { return }
                    return try await self.delete(volumeID: volumeID, directoryID: directoryID, path: name)
                } catch AFPError.afpError(let code, _) where code == AFPResultCode.fileBusy.rawValue {
                    // The server opened the file only now, after the transfer had stopped waiting. It is closed next.
                    if busyFile == nil { busyFile = try await fileID() }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }
}
