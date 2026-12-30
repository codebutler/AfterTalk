import CImGui

/// Wraps `BeginTable`/`EndTable` to create a table layout.
public struct Table: UIComponent {
    private let strId: String
    private let columns: Int32
    private var flags: Int32
    private var outerSize: ImVec2
    private var innerWidth: Float
    private let content: () -> Void

    public init(
        _ strId: String,
        columns: Int32,
        flags: Int32 = 0,
        outerSize: ImVec2 = ImVec2(0, 0),
        innerWidth: Float = 0.0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.strId = strId
        self.columns = columns
        self.flags = flags
        self.outerSize = outerSize
        self.innerWidth = innerWidth
        self.content = content
    }

    public func render() {
        if ImGui.BeginTable(strId, columns, flags, outerSize, innerWidth) {
            content()
            ImGui.EndTable()
        }
    }

    /// Sets the table flags.
    public func flags(_ flags: Int32) -> Table {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the outer size of the table.
    public func outerSize(_ size: ImVec2) -> Table {
        var copy = self
        copy.outerSize = size
        return copy
    }

    /// Sets the inner width of the table.
    public func innerWidth(_ width: Float) -> Table {
        var copy = self
        copy.innerWidth = width
        return copy
    }
}

/// Calls `ImGui::TableNextRow` to begin a new table row.
public struct TableNextRow: UIComponent {
    private var flags: Int32
    private var minRowHeight: Float

    public init(flags: Int32 = 0, minRowHeight: Float = 0.0) {
        self.flags = flags
        self.minRowHeight = minRowHeight
    }

    public func render() {
        ImGui.TableNextRow(flags, minRowHeight)
    }

    /// Sets the row flags.
    public func flags(_ flags: Int32) -> TableNextRow {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the minimum row height.
    public func minRowHeight(_ height: Float) -> TableNextRow {
        var copy = self
        copy.minRowHeight = height
        return copy
    }
}

/// Calls `ImGui::TableNextColumn` to advance to the next column.
public struct TableNextColumn: UIComponent {
    public init() {}

    public func render() {
        _ = ImGui.TableNextColumn()
    }
}

/// Calls `ImGui::TableSetColumnIndex` to set the current column by index.
public struct TableSetColumnIndex: UIComponent {
    private let index: Int32

    public init(_ index: Int32) {
        self.index = index
    }

    public func render() {
        _ = ImGui.TableSetColumnIndex(index)
    }
}

/// Calls `ImGui::TableSetupColumn` to configure a table column.
public struct TableSetupColumn: UIComponent {
    private let label: String
    private var flags: Int32
    private var initWidthOrWeight: Float
    private var userId: UInt32

    public init(
        _ label: String,
        flags: Int32 = 0,
        initWidthOrWeight: Float = 0.0,
        userId: UInt32 = 0
    ) {
        self.label = label
        self.flags = flags
        self.initWidthOrWeight = initWidthOrWeight
        self.userId = userId
    }

    public func render() {
        ImGui.TableSetupColumn(label, flags, initWidthOrWeight, userId)
    }

    /// Sets the column flags.
    public func flags(_ flags: Int32) -> TableSetupColumn {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the initial width or weight of the column.
    public func initWidthOrWeight(_ value: Float) -> TableSetupColumn {
        var copy = self
        copy.initWidthOrWeight = value
        return copy
    }

    /// Sets the user ID for the column.
    public func userId(_ id: UInt32) -> TableSetupColumn {
        var copy = self
        copy.userId = id
        return copy
    }
}

/// Calls `ImGui::TableSetupScrollFreeze` to freeze rows and/or columns for scrolling.
public struct TableSetupScrollFreeze: UIComponent {
    private let cols: Int32
    private let rows: Int32

    public init(cols: Int32, rows: Int32) {
        self.cols = cols
        self.rows = rows
    }

    public func render() {
        ImGui.TableSetupScrollFreeze(cols, rows)
    }
}

/// Calls `ImGui::TableHeadersRow` to render a header row using previously configured columns.
public struct TableHeadersRow: UIComponent {
    public init() {}

    public func render() {
        ImGui.TableHeadersRow()
    }
}

/// Calls `ImGui::TableHeader` to render a single column or inline section header cell.
public struct TableHeader: UIComponent {
    private let label: String

    public init(_ label: String) {
        self.label = label
    }

    public func render() {
        ImGui.TableHeader(label)
    }
}

/// Calls `ImGui::TableSetBgColor` to set the background color of a table element.
public struct TableSetBgColor: UIComponent {
    private let target: Int32
    private let color: UInt32
    private var columnN: Int32

    public init(target: Int32, color: UInt32, columnN: Int32 = -1) {
        self.target = target
        self.color = color
        self.columnN = columnN
    }

    public func render() {
        ImGui.TableSetBgColor(target, color, columnN)
    }

    /// Sets the column index for the background color.
    public func columnN(_ column: Int32) -> TableSetBgColor {
        var copy = self
        copy.columnN = column
        return copy
    }
}

/// Checks `ImGui::TableGetSortSpecs` and invokes the handler when sort specs are dirty.
public struct OnTableSortSpecs: UIComponent {
    private let handler: (UInt32, Bool) -> Void

    public init(_ handler: @escaping (UInt32, Bool) -> Void) {
        self.handler = handler
    }

    public func render() {
        guard let sortSpecs = ImGui.TableGetSortSpecs() else { return }
        if sortSpecs.pointee.SpecsDirty {
            if sortSpecs.pointee.SpecsCount > 0, let specs = sortSpecs.pointee.Specs {
                let spec = specs.pointee
                let ascending = spec.SortDirection == ImGuiSortDirection_Ascending
                handler(spec.ColumnUserID, ascending)
            }
            sortSpecs.pointee.SpecsDirty = false
        }
    }
}
