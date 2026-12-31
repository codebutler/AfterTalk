// RemoteText.swift
// AfterTalkCLI
//
// Prints text that came from another computer.

import Foundation
import Utilities

/// Prints one line that may hold names or text from another computer.
///
/// Control characters are shown as `^X`, so that such text cannot rewrite the screen, forge a line of
/// its own or drive the terminal in other ways (ECMA-48 control sequences).
func printLine(_ line: String) {
    print(line.sanitizedForDisplay())
}

/// Prints text from another computer that may have several lines, such as a clipboard.
///
/// On a terminal, control characters other than tabs are shown as `^X`. A file or another program gets
/// the text unchanged.
func printText(_ text: String) {
    print(isatty(STDOUT_FILENO) != 0 ? terminalText(text) : text)
}

/// `text` made safe for a terminal, with its lines and tabs kept. Classic Mac OS ends lines with CR.
func terminalText(_ text: String) -> String {
    text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        .map { line in
            line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { String($0).sanitizedForDisplay() }
                .joined(separator: "\t")
        }
        .joined(separator: "\n")
}
