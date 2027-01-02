public import Foundation

/// Finds the document in a print job that has printer commands around it.
///
/// Drivers for printers that know several languages send HP's Printer Job Language first (*Printer Job Language
/// Technical Reference Manual*, chapters 2 and 3): the Universal Exit Language command, lines that start with
/// `@PJL`, and the same command again after the document. Some drivers also put Ctrl-D around PostScript.
public enum PrinterJobLanguage {
    /// Universal Exit Language, `ESC % -12345X`.
    private static let exitLanguage = Data("\u{1B}%-12345X".utf8)
    private static let commandPrefix = Data("@PJL".utf8)
    /// More than this is not a command line.
    private static let maxLineLength = 4096

    /// `job` without the commands. A job that has none comes back unchanged.
    public static func document(in job: Data) -> Data {
        var start = job.startIndex
        var hasCommands = false
        while start < job.endIndex {
            let rest = job[start...]
            if rest.starts(with: exitLanguage) {
                start += exitLanguage.count
                hasCommands = true
            } else if hasCommands, rest.starts(with: commandPrefix),
                      let lineEnd = rest.prefix(maxLineLength).firstIndex(of: 0x0A) {
                start = lineEnd + 1
            } else if rest.first == 0x04 || (hasCommands && (rest.first == 0x0D || rest.first == 0x0A)) {
                start += 1
            } else {
                break
            }
        }
        guard start > job.startIndex else { return job }
        var document = job[start...]
        if hasCommands, let end = document.suffix(1024).range(of: exitLanguage)?.lowerBound {
            document = document[..<end]
        }
        while document.last == 0x04 { document = document.dropLast() }
        return Data(document)
    }
}
