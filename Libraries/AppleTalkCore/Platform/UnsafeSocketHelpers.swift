#if !os(WASI)
// UnsafeSocketHelpers.swift
// AppleTalkCore
//
// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrappers for
// POSIX sockaddr pointer rebinding, C strings, and raw byte buffers.
//
// In Swift 6.2 and 6.3, `withUnsafePointer`, `withUnsafeMutablePointer`,
// `Array.withUnsafeBytes`, `Array.withUnsafeMutableBytes`,
// `Array.withUnsafeMutableBufferPointer`, and `String.withCString` require `unsafe`
// at the call site; in Swift 6.4+, the stdlib marks their outer wrappers `@safe`
// and flags an outer `unsafe` as `#UnnecessaryUnsafe`. Isolating `#if compiler(>=6.4)`
// here keeps every POSIX call site clean with zero warnings under
// `.strictMemorySafety()` + `.treatAllWarnings(as: .error)` across Swift 6.2 (Linux CI),
// Swift 6.3 (macOS CI), and Swift 6.4+ (local Xcode / WASI CI).

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@unsafe
internal func withSockAddr<T, R>(
    _ addr: inout T,
    _ body: (UnsafePointer<sockaddr>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try withUnsafePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #else
    return try unsafe withUnsafePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #endif
}

@unsafe
internal func withMutableSockAddr<T, R>(
    _ addr: inout T,
    _ body: (UnsafeMutablePointer<sockaddr>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try withUnsafeMutablePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #else
    return try unsafe withUnsafeMutablePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #endif
}

@unsafe
internal func withByteBufferCompat<R>(
    _ buffer: [UInt8],
    _ body: (UnsafeRawBufferPointer) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try buffer.withUnsafeBytes { raw in
        try unsafe body(raw)
    }
    #else
    return try unsafe buffer.withUnsafeBytes { raw in
        try unsafe body(raw)
    }
    #endif
}

@unsafe
internal func withMutableByteBuffer<R>(
    _ buffer: inout [UInt8],
    _ body: (UnsafeMutableRawBufferPointer) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try buffer.withUnsafeMutableBytes { raw in
        try unsafe body(raw)
    }
    #else
    return try unsafe buffer.withUnsafeMutableBytes { raw in
        try unsafe body(raw)
    }
    #endif
}

@unsafe
internal func withMutableBufferPointerCompat<T, R>(
    _ array: inout [T],
    _ body: (UnsafeMutableBufferPointer<T>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try array.withUnsafeMutableBufferPointer { buf in
        try unsafe body(buf)
    }
    #else
    return try unsafe array.withUnsafeMutableBufferPointer { buf in
        try unsafe body(buf)
    }
    #endif
}

@unsafe
internal func withMutablePointerCompat<T, R>(
    to value: inout T,
    _ body: (UnsafeMutablePointer<T>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try withUnsafeMutablePointer(to: &value) { ptr in
        try unsafe body(ptr)
    }
    #else
    return try unsafe withUnsafeMutablePointer(to: &value) { ptr in
        try unsafe body(ptr)
    }
    #endif
}

@unsafe
internal func withCStringCompat<R>(
    _ string: String,
    _ body: (UnsafePointer<CChar>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try string.withCString { cStr in
        try unsafe body(cStr)
    }
    #else
    return try unsafe string.withCString { cStr in
        try unsafe body(cStr)
    }
    #endif
}
#endif // !os(WASI)
