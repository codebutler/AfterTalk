// ANAService+CopyQuit.swift
// AfterTalkGUI
//
// MainActor service actions for authentic Apple Network Assistant 4.0 / ARD 1.x
// Copy Items (`0x28`/`0x0F`/`0x2A`/`0x02`/`0x2B` dual-fork push + Copy & Open)
// and Quit Applications (`0x41`, 0-byte payload).

import Foundation
import AppleNetworkAssistant
import AfterTalkMCP
import SwiftImGui

/// Authentic ANA 4.0 `MENU 2900` destination choices (`Network_Assistant.pef @ 0x91B32`)
/// exposed in the Classic Mac OS 9 Platinum Copy Items dialog.
enum ANACopyDestinationChoice: Int32, CaseIterable {
    case desktopFolder = 0
    case topOfDisk = 1
    case systemFolder = 2
    case extensionsFolder = 3
    case controlPanelsFolder = 4
    case preferencesFolder = 5
    case appleMenuItemsFolder = 6
    case documentsFolder = 7
    case fontsFolder = 8
    case startupItemsFolder = 9
    case shutdownItemsFolder = 10
    case sameRelativeLocation = 11
    case customPath = 12

    static let labels: [String] = [
        "Desktop Folder",
        "Top Folder of the Disk",
        "System Folder",
        "Extensions Folder",
        "Control Panels Folder",
        "Preferences Folder",
        "Apple Menu Items Folder",
        "Documents Folder",
        "Fonts Folder",
        "Startup Items Folder",
        "Shutdown Items Folder",
        "Same Relative Location",
        "Specify full path...",
    ]

    func destination(customPath: String) -> ANACopyDestination {
        switch self {
        case .desktopFolder: return .desktop
        case .topOfDisk: return .topOfDisk
        case .systemFolder: return .systemFolder
        case .extensionsFolder: return .extensions
        case .controlPanelsFolder: return .controlPanels
        case .preferencesFolder: return .preferences
        case .appleMenuItemsFolder: return .appleMenuItems
        case .documentsFolder: return .documents
        case .fontsFolder: return .fonts
        case .startupItemsFolder: return .startupItems
        case .shutdownItemsFolder: return .shutdownItems
        case .sameRelativeLocation: return .sameRelative()
        case .customPath:
            return .customPath(customPath.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

extension ANAService {

    // MARK: - Dialogs of the main window

    func openMessageDialog(for machine: ANALabMachine, draft: String = "") {
        dialogMachine = machine
        messageBodyDraft = draft
        showSendMessageModal = true
    }

    func openLockDialog(for machine: ANALabMachine) {
        dialogMachine = machine
        lockMessageDraft = machine.curtainMessage.isEmpty
            ? "Eyes on the front of the room."
            : machine.curtainMessage
        showLockModal = true
    }

    func openLaunchDialog(for machine: ANALabMachine) {
        dialogMachine = machine
        launchAppDraft = "SimpleText"
        showLaunchAppModal = true
    }

    /// Actions that can lose something on the Mac, so they run only after an alert.
    enum ConfirmedAction {
        case power(ANAPowerAction)
        case emptyTrash
        case logoutUser

        var title: String {
            switch self {
            case .power(let action): action.description
            case .emptyTrash: "Empty Trash"
            case .logoutUser: "Log Out"
            }
        }

        func question(computerName: String) -> String {
            switch self {
            case .power(let action): "\(action.description) \"\(computerName)\"?"
            case .emptyTrash: "Empty the Trash on \"\(computerName)\"?"
            case .logoutUser: "Log out the user of \"\(computerName)\"?"
            }
        }

        var consequence: String {
            switch self {
            case .power, .logoutUser: "Unsaved work on the vintage Mac may be lost."
            case .emptyTrash: "The items in the Trash will be deleted permanently."
            }
        }
    }

    func confirm(_ action: ConfirmedAction, for machine: ANALabMachine) {
        dialogMachine = machine
        actionToConfirm = action
        showConfirmModal = true
    }

    func perform(_ action: ConfirmedAction, on machine: ANALabMachine, useHelper: Bool) {
        switch action {
        case .power(let action): performPowerAction(action, on: machine, useHelper: useHelper)
        case .emptyTrash: emptyTrash(on: machine, useHelper: useHelper)
        case .logoutUser: logoutUser(on: machine, useHelper: useHelper)
        }
    }

    /// Open the Copy Items modal pre-targeted at `machine`.
    func openCopyItemsModal(for machine: ANALabMachine, initialPath: String? = nil) {
        selectedMachineID = machine.id
        dialogMachine = machine
        if let initialPath {
            copyItemsSourcePathDraft = initialPath
        }
        showCopyItemsModal = true
    }

    /// Open the Quit Applications confirmation modal pre-targeted at `machine`.
    func openQuitAppsModal(for machine: ANALabMachine) {
        selectedMachineID = machine.id
        dialogMachine = machine
        showQuitAppsModal = true
    }

    /// Copy a local file or folder (preserving dual forks + FinderInfo, with optional
    /// MacBinary/BinHex unwrapping and Copy & Open) to `machine`.
    func copyItems(
        localPath: String,
        destination: ANACopyDestination,
        conflictPolicy: ANACopyConflictPolicy,
        copyAndOpen: Bool,
        unwrapArchives: Bool,
        on machine: ANALabMachine,
        useHelper: Bool
    ) {
        let trimmedPath = localPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return }

        let displayName = URL(fileURLWithPath: (trimmedPath as NSString).expandingTildeInPath).lastPathComponent

        if isDemoMode {
            takeStagedCopyItem(at: trimmedPath).map(StagedItem.remove(at:))
            if copyAndOpen {
                var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                    computerName: machine.endpoint.name,
                    desktopTheme: machine.desktopTheme
                )
                state.frontmostApplication = displayName
                machine.syntheticState = state
                refreshSyntheticVisuals(for: machine)
            }
            for win in remoteWindows where win.machineID == machine.id {
                win.statusText = copyAndOpen ? "Copied & opened \(displayName)" : "Copied \(displayName)"
            }
            return
        }

        if let session = machine.activeSession {
            let staged = takeStagedCopyItem(at: trimmedPath)
            copyingMachineIDs.append(machine.id)
            showCopyStatus("Copying \u{201C}\(displayName)\u{201D}...", for: machine)

            Task { @MainActor [weak self] in
                defer { staged.map(StagedItem.remove(at:)) }
                guard let self else { return }
                defer {
                    if let index = self.copyingMachineIDs.firstIndex(of: machine.id) {
                        self.copyingMachineIDs.remove(at: index)
                    }
                }
                do {
                    let item = try await PlatformBridge.loadLocalANACopyItem(
                        fromLocalPath: trimmedPath,
                        unwrapArchives: unwrapArchives
                    )

                    let result = try await session.copyItem(
                        item,
                        to: destination,
                        conflictPolicy: conflictPolicy,
                        copyAndOpen: copyAndOpen
                    ) { [weak self] update in
                        Task { @MainActor [weak self] in
                            // The last update can arrive after the copy has ended.
                            guard let self, self.copyingMachineIDs.contains(machine.id) else { return }
                            let percent = Int((update.fractionCompleted * 100.0).rounded())
                            self.showCopyStatus("Copying \u{201C}\(update.currentItemName)\u{201D} (\(percent)%)...", for: machine)
                        }
                    }

                    let verb = result.openedAfterCopy ? "Copied and opened" : "Copied"
                    self.showCopyStatus("\(verb) \u{201C}\(item.name)\u{201D}", for: machine)
                } catch {
                    machine.statusText = "Connected"
                    for win in self.remoteWindows where win.machineID == machine.id { win.updateStatusText() }
                    self.requestFailed(error, session: session, machine: machine, title: "Could not copy \u{201C}\(displayName)\u{201D}.")
                }
            }
        } else {
            promptPassword(
                for: machine,
                action: .copyItems(
                    localPath: trimmedPath,
                    destination: destination,
                    conflictPolicy: conflictPolicy,
                    copyAndOpen: copyAndOpen,
                    unwrapArchives: unwrapArchives
                )
            )
        }
    }

    /// Shows how a copy goes in the Chooser's list and in the windows that show the Mac's screen.
    private func showCopyStatus(_ text: String, for machine: ANALabMachine) {
        machine.statusText = text
        for win in remoteWindows where win.machineID == machine.id { win.statusText = text }
    }

    /// Quit all running applications on `machine` via authentic ANA 4.0 opcode `0x41`
    /// (leaves Finder open on Classic Mac OS; logs out console user on Mac OS X ARD).
    func quitApplications(on machine: ANALabMachine, useHelper: Bool) {
        if isDemoMode {
            var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                computerName: machine.endpoint.name,
                desktopTheme: machine.desktopTheme
            )
            state.frontmostApplication = "Finder"
            machine.syntheticState = state
            if var inv = machine.inventory {
                inv = ANAInventoryReport(
                    computerName: inv.computerName,
                    machineModel: inv.machineModel,
                    cpuDescription: inv.cpuDescription,
                    ramMegabytes: inv.ramMegabytes,
                    osVersion: inv.osVersion,
                    networkAssistantVersion: inv.networkAssistantVersion,
                    appleTalkAddress: inv.appleTalkAddress,
                    ipAddress: inv.ipAddress,
                    macAddress: inv.macAddress,
                    screenWidth: inv.screenWidth,
                    screenHeight: inv.screenHeight,
                    colorDepthBits: inv.colorDepthBits,
                    frontmostApplication: "Finder",
                    mountedVolumes: inv.mountedVolumes,
                    isScreenLocked: inv.isScreenLocked,
                    curtainMessage: inv.curtainMessage
                )
                machine.inventory = inv
            }
            refreshSyntheticVisuals(for: machine)
            return
        }

        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.quitApplications(.allApplications)
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .quitApplications)
        }
    }
}
