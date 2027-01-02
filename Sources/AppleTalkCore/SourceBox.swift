// SourceBox.swift
// AppleTalkCore

#if !os(WASI)
/// Holds a dispatch source, so that it can be taken out of a ``Locked`` and cancelled outside of the lock.
///
/// Unchecked, because Dispatch on Linux does not mark its sources as `Sendable`, as it does on the Mac. They may be
/// used from any thread there too.
struct SourceBox<Source>: @unchecked Sendable {
    let value: Source

    init(_ value: Source) { self.value = value }
}
#endif
