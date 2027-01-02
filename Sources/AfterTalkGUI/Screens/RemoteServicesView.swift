// RemoteServicesView.swift
// AfterTalkGUI
//
// The services of a remote daemon, below the host banner of the main window. It takes the place of the
// toolbar, map and Chooser there, because those control the services of this computer.

import AfterTalkDaemon
import CImGui
import SwiftImGui

/// What the person can do with a service of a remote daemon.
enum RemoteServiceAction: String {
    case start, stop, restart
}

/// The services of another computer, which take the place of the toolbar, map and Chooser.
@MainActor
struct RemoteServicesView: Screen {
    let host: RemoteHostController
    let session: RemoteHostSession

    private var selected: DaemonServiceSummary? {
        session.remoteServices.first { $0.id == host.selectedServiceID }
    }

    private var isConnected: Bool { session.connectionState == .connected }

    /// Why the buttons can't be used, for their tooltip.
    private var blockedReason: String? {
        if !isConnected { return "The connection to this host is lost." }
        if session.role == .readOnly { return "This key may only look at the host." }
        return nil
    }

    private func canPerform(_ action: RemoteServiceAction) -> Bool {
        guard blockedReason == nil, let selected, host.pendingServiceID == nil else { return false }
        switch action {
        case .start: return selected.state == .stopped || selected.state == .failed
        case .stop, .restart: return selected.state == .running
        }
    }

    @UIBuilder var body: Void {
        let margin: Float = 12
        let origin = UI.cursorPos
        let size = ImVec2(max(300, UI.contentRegionAvail.x - margin * 2), UI.contentRegionAvail.y - margin * 2)
        SetCursorPos(ImVec2(origin.x + margin, origin.y + margin))
        Child("##remote_services", size: size, childFlags: 0) { [self] in
            Caption(
                "Services stay as you set them here until the host's daemon restarts. Change their settings on "
                    + "\(session.hostName), in daemon.json or with \"aft daemon config\".",
                wrapped: true
            )
            Spacing()
            BottomDockedLayout("##remote_services_layout", spacing: 8, minContentHeight: 120) { [self] tableH in
                renderTable(size: ImVec2(size.x, tableH))
            } footer: { [self] in
                renderButtons(width: size.x)
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
    }

    /// The buttons, and to their left the last error. In a row of its own it would leave a gap when there is none.
    @UIBuilder private func renderButtons(width: Float) -> Void {
        let start = UI.cursorPos
        let buttons = [button("Start", .start), button("Stop", .stop), button("Restart", .restart)]
        if !host.serviceError.isEmpty {
            let room = width - ListButtonBar.width(of: buttons) - ErrorText.textIndent - 12
            let text = TextFit.line(host.serviceError, font: AppFonts.geneva, maxWidth: room)
            SetCursorPosY(start.y + (UI.frameHeight - 16) / 2)
            if text == host.serviceError {
                ErrorText(text, wrapped: false)
            } else {
                Group { ErrorText(text, wrapped: false) }.tooltip(host.serviceError)
            }
            SetCursorPos(start)
        }
        ListButtonBar(id: "remote_service", width: width, others: buttons)
    }

    private func button(_ title: String, _ action: RemoteServiceAction) -> ListButtonBar.Item {
        ListButtonBar.Item(title, enabled: canPerform(action), tooltip: blockedReason) {
            guard let selected else { return }
            host.perform(action, onService: selected.id)
        }
    }

    @UIBuilder private func renderTable(size: ImVec2) -> Void {
        let stretch = ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue)
        let services = session.remoteServices
        ListTable("##remote_services_table", columns: 4, size: size) { [self] in
            TableSetupColumn("Service", flags: stretch, initWidthOrWeight: 0.36)
            TableSetupColumn("ID", flags: stretch, initWidthOrWeight: 0.18)
            TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 84)
            TableSetupColumn("Details", flags: stretch, initWidthOrWeight: 0.46)
            TableSetupScrollFreeze(cols: 0, rows: 1)
            TableHeadersRow()
            if services.isEmpty {
                TableNextRow()
                TableNextColumn()
                TextDisabled("No services in daemon.json.")
            }
            ForEachIndex(services.indices) { [self] i in
                let service = services[i]
                let isSelected = service.id == host.selectedServiceID
                let textColor = UI.platinumRowTextColor(selected: isSelected)
                ListTableRow(selected: isSelected)
                TableNextColumn()
                Selectable(
                    "##remote_service_\(service.id)",
                    selected: .constant(isSelected),
                    flags: ImGuiSelectableFlags(
                        ImGuiSelectableFlags_SpanAllColumns.rawValue | ImGuiSelectableFlags_AllowOverlap.rawValue
                    )
                ) { [self] in
                    host.selectedServiceID = service.id
                }
                .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                SameLine(spacing: 0)
                StatusDot(dot(service))
                SameLine(spacing: 6)
                Text(service.kind.displayName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textColor)
                TableNextColumn()
                Text(service.id).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textColor)
                TableNextColumn()
                Text(statusText(service)).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textColor)
                TableNextColumn()
                Text(service.lastError ?? service.details["server_name"]?.stringValue ?? "")
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textColor)
            }
        }
    }

    private func dot(_ service: DaemonServiceSummary) -> StatusDot.State {
        guard isConnected else { return .inactive }
        switch service.state {
        case .running: return host.pendingServiceID == service.id ? .caution : .active
        case .starting: return .caution
        case .failed: return .error
        case .stopped: return .inactive
        }
    }

    private func statusText(_ service: DaemonServiceSummary) -> String {
        guard isConnected else { return "Unknown" }
        if host.pendingServiceID == service.id { return "Working..." }
        switch service.state {
        case .running: return "Running"
        case .starting: return "Starting..."
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        }
    }
}
