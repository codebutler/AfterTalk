// ANAModals.swift
// AfterTalkGUI
//
// Dialogs that both the Chooser's Network Assistant list and a remote screen window show for one computer.

import Foundation
import SwiftImGui
import CImGui
import AppleNetworkAssistant

/// What the Network Assistant dialogs have in common.
private enum ANAModal {
    static let width: Float = 440
}

/// Asks for a text message to show on the other computer.
@MainActor
struct ANAMessageModal: Screen {
    let name: String
    let trigger: Binding<Bool>
    let computerName: String
    let draft: Binding<String>
    let send: () -> Void

    @UIBuilder var body: Void {
        ANATextModal(
            name: name,
            trigger: trigger,
            prompt: "Send a text message to \"\(computerName)\":",
            draft: draft,
            actionTitle: "Send",
            needsText: true,
            action: send
        )
    }
}

/// Asks for the message that a locked screen shows.
@MainActor
struct ANALockModal: Screen {
    let name: String
    let trigger: Binding<Bool>
    let computerName: String
    let draft: Binding<String>
    let lock: () -> Void

    @UIBuilder var body: Void {
        ANATextModal(
            name: name,
            trigger: trigger,
            prompt: "Lock the screen on \"\(computerName)\" with a curtain message:",
            draft: draft,
            actionTitle: "Lock",
            needsText: false,
            action: lock
        )
    }
}

/// A Network Assistant dialog with one text field.
@MainActor
private struct ANATextModal: Screen {
    let name: String
    let trigger: Binding<Bool>
    let prompt: String
    let draft: Binding<String>
    let actionTitle: String
    let needsText: Bool
    let action: () -> Void

    @UIBuilder var body: Void {
        OpenPopupTrigger(name, trigger: trigger)
        PopupModal(name) { [self] in
            let fieldX = UI.cursorPos.x + 76
            Text(prompt)
            Spacing()
            Text("Message:").alignTextToFramePadding()
            SameLine(offsetFromStartX: fieldX)
            SetNextItemWidth(ANAModal.width - 76)
            InputText("##ana_text", text: draft)

            let hasText = !draft.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { CloseCurrentPopup.now() },
                    DialogButton(actionTitle, minWidth: 84, enabled: hasText || !needsText, isDefault: true) {
                        action()
                        CloseCurrentPopup.now()
                    },
                ],
                width: ANAModal.width
            )
        }
    }
}

/// What the other computer said about its hardware and software.
@MainActor
struct ANAInventoryModal: Screen {
    let name: String
    let trigger: Binding<Bool>
    let report: ANAInventoryReport?

    @UIBuilder var body: Void {
        OpenPopupTrigger(name, trigger: trigger)
        PopupModal(name) { [self] in
            if let report {
                ANAInventoryReportBody(report: report)
            } else {
                TextDisabled("No inventory report available.")
            }
            DialogButtonBar(
                trailing: [
                    DialogButton("OK", minWidth: 80, isDefault: true) { CloseCurrentPopup.now() },
                ],
                width: ANAModal.width
            )
        }
    }
}

/// The list of facts that another computer has reported about itself.
@MainActor
private struct ANAInventoryReportBody: Screen {
    let report: ANAInventoryReport

    @UIBuilder var body: Void {
        Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            Text(report.computerName)
            Caption("\(report.osVersion), \(report.networkAssistantVersion)")
        }

        Spacing()
        PlatinumGroupBox("Hardware & Network", width: ANAModal.width) {
            GenevaScope {
                let labelX = UI.cursorPos.x + 112
                if !report.cpuDescription.isEmpty {
                    LabelValueRow("Processor:", report.cpuDescription, labelRightX: labelX)
                }
                if report.ramMegabytes > 0 {
                    LabelValueRow("Memory:", "\(report.ramMegabytes) MB", labelRightX: labelX)
                }
                if report.screenWidth > 0 {
                    LabelValueRow(
                        "Display:",
                        "\(report.screenWidth) × \(report.screenHeight) (\(report.colorDepthBits)-bit)",
                        labelRightX: labelX
                    )
                }
                LabelValueRow(
                    "AppleTalk:",
                    report.appleTalkAddress.isEmpty ? "—" : report.appleTalkAddress,
                    labelRightX: labelX
                )
                LabelValueRow("IP Address:", report.ipAddress.isEmpty ? "—" : report.ipAddress, labelRightX: labelX)
            }
        }

        Spacing()
        PlatinumGroupBox("Software & Session", width: ANAModal.width) {
            GenevaScope {
                let labelX = UI.cursorPos.x + 112
                LabelValueRow(
                    "Screen Lock:",
                    report.isScreenLocked ? "Locked (\(report.curtainMessage))" : "Unlocked",
                    labelRightX: labelX
                )
                if !report.frontmostApplication.isEmpty {
                    LabelValueRow("Frontmost App:", report.frontmostApplication, labelRightX: labelX)
                }
                if !report.mountedVolumes.isEmpty {
                    LabelValueRow("Volumes:", report.mountedVolumes.joined(separator: ", "), labelRightX: labelX)
                }
            }
        }
    }
}
