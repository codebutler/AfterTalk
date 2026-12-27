#if !os(WASI)
// PlatformTerminal.swift
// AppleTalkCore
//
// Isolated terminal echo helper so `Darwin`/`Glibc` stay strictly internal in
// `DarwinNetworking.swift` and `LinuxNetworking.swift` under SE-0409
// (`InternalImportsByDefault`), exposing only `struct termios`.

#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
public import struct Darwin.termios

extension DarwinPlatformServices {
    public static func disableTerminalEcho(_ settings: inout termios) {
        settings.c_lflag &= ~terminalEchoAndCanonicalMask
    }
}
#elseif os(Linux)
public import struct Glibc.termios

extension LinuxPlatformServices {
    public static func disableTerminalEcho(_ settings: inout termios) {
        settings.c_lflag &= ~terminalEchoAndCanonicalMask
    }
}
#endif
#endif // !os(WASI)
