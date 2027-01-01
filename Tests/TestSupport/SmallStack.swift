// SmallStack.swift
// TestSupport

import Foundation

/// The stack size that macOS gives every thread but the main one: 512 KB.
///
/// The address and thread sanitizers make each function use several times as much stack, which says nothing
/// about the app, so there it is 4 MB.
public let smallStackSize = isSanitized ? 4 * 1024 * 1024 : 512 * 1024

private let isSanitized: Bool = {
    guard let program = dlopen(nil, RTLD_NOW) else { return false }
    return dlsym(program, "__asan_init") != nil || dlsym(program, "__tsan_init") != nil
}()

/// Runs `body` on a thread of its own with a stack of ``smallStackSize``.
public func onSmallStack<Result: Sendable>(_ body: @escaping @Sendable () -> Result) async -> Result {
    await withCheckedContinuation { continuation in
        let thread = Thread { continuation.resume(returning: body()) }
        thread.stackSize = smallStackSize
        thread.start()
    }
}
