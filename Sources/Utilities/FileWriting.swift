// FileWriting.swift
// Utilities
//
// Cross-platform atomic file write helper. WASI (`wasm32-unknown-wasip1`) does
// not support Foundation's `.atomic` temporary-file rename option, so callers
// use `writeAtomicallyIfSupported(to:)` instead of scattering `#if os(WASI)`
// guards across every persistence site.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

extension Data {
    /// Writes data to `url` atomically on native platforms and directly on WASI.
    public func writeAtomicallyIfSupported(to url: URL) throws {
        #if os(WASI)
        try write(to: url)
        #else
        try write(to: url, options: .atomic)
        #endif
    }
}
