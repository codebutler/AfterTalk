// AppResources.swift
// AfterTalkGUI
//
// Locates bundled fonts and icons.
//
// The GUI builds two ways: as a SwiftPM executable target for development,
// where resources live in a generated resource bundle reachable via
// `Bundle.module`, and as the shipping Xcode application target, where they are
// copied into the app bundle's Resources directory and `Bundle.module` does not
// exist. Everything goes through `AppResources.bundle` so neither build has to
// know which one it is.

import Foundation

enum AppResources {
    #if SWIFT_PACKAGE
    static let bundle = Bundle.module
    #else
    static let bundle = Bundle.main
    #endif
}
