import CImGui
import Foundation

/// What Dear ImGui remembers about windows and tables (column widths, sort order), for the contexts of all
/// native windows together.
///
/// Every native window has a Dear ImGui context of its own. If each one wrote the whole settings file, a
/// window that was opened earlier and closed later would put back its old copy of the other windows'
/// settings. So a context only adds the sections that changed in it.
@MainActor
final class WindowSettingsStore {
    private let path: String
    /// The text of each section of the file, by its heading, such as `[Table][0x1234ABCD,3]`.
    private(set) var sections: [String: String]
    private var order: [String]
    /// What each open context wrote last, or right after it was loaded.
    private var written: [OpaquePointer: [String: String]] = [:]

    init(path: String) {
        self.path = path
        (order, sections) = ([], [:])
        readFile()
    }

    /// Takes over what the file has now, also from another running copy of the app.
    private func readFile() {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        for (heading, text) in Self.parse(text) where sections.updateValue(text, forKey: heading) == nil {
            order.append(heading)
        }
    }

    /// Gives a new context, which has shown nothing yet, the settings of all windows.
    func load(into context: OpaquePointer) {
        let text = order.compactMap { sections[$0] }.joined()
        if !text.isEmpty {
            withCurrent(context) { ImGui.LoadIniSettingsFromMemory(text, text.utf8.count) }
        }
        written[context] = currentSections(of: context)
    }

    /// Takes over what changed, when Dear ImGui says that there is something to save.
    func saveIfChanged(_ context: OpaquePointer) {
        let wantsSaving = withCurrent(context) {
            let io = ImGui.GetIO()
            defer { io.pointee.WantSaveIniSettings = false }
            return io.pointee.WantSaveIniSettings
        }
        if wantsSaving { save(context) }
    }

    /// Takes over what changed in a context that is about to be destroyed.
    func saveAndForget(_ context: OpaquePointer) {
        save(context)
        written[context] = nil
    }

    private func save(_ context: OpaquePointer) {
        let now = currentSections(of: context)
        let before = written[context] ?? [:]
        written[context] = now
        guard now.contains(where: { before[$0.key] != $0.value }) else { return }
        readFile()
        var hasChanged = false
        for (heading, text) in now where before[heading] != text && sections[heading] != text {
            if sections.updateValue(text, forKey: heading) == nil { order.append(heading) }
            hasChanged = true
        }
        guard hasChanged else { return }
        try? order.compactMap { sections[$0] }.joined().write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func currentSections(of context: OpaquePointer) -> [String: String] {
        let text = withCurrent(context) { ImGui.SaveIniSettingsToMemory(nil).map { String(cString: $0) } ?? "" }
        return Dictionary(Self.parse(text).map { ($0.heading, $0.text) }, uniquingKeysWith: { _, last in last })
    }

    private func withCurrent<T>(_ context: OpaquePointer, _ body: () -> T) -> T {
        let previous = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(context)
        defer { ImGui.SetCurrentContext(previous) }
        return body()
    }

    /// The sections of a settings file. Each starts with a line in brackets, as in
    /// `ImGui::LoadIniSettingsFromMemory`.
    static func parse(_ text: String) -> [(heading: String, text: String)] {
        var result: [(heading: String, text: String)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("["), line.hasSuffix("]") {
                result.append((String(line), "\n\(line)\n"))
            } else if !result.isEmpty {
                result[result.count - 1].text += "\(line)\n"
            }
        }
        return result
    }
}
