// SerialDevicePicker.swift
// AfterTalkGUI
//
// Reusable Classic Mac OS 9 Platinum serial/USB device picker implementing the
// `Custom Path...` pop-up pattern: shows a single `Serial Port:` / `USB Device:`
// pop-up + `Refresh` button, and reveals the `Device Path:` text field underneath
// only when `"Custom Path..."` is selected or the current path is not in the
// detected device list.

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore

/// Reusable Platinum pop-up picker for serial ports and TashTalk USB LocalTalk adapters.
///
/// Follows the Classic Mac OS `Custom Path...` pop-up pattern:
/// - Lists all detected `SerialPortDevice` entries (or a disabled empty-state row when none
///   are detected), followed by a separator and `"Custom Path..."`.
/// - Hides the `Device Path:` text input whenever a detected device is selected (or when no
///   devices are detected and the path is empty).
/// - Reveals the `Device Path:` input directly underneath when `"Custom Path..."` is chosen
///   or when a non-empty saved/entered path is not present in `devices`.
@MainActor
struct SerialDevicePicker: Screen {
    /// Menu label and active preview string for manual device path entry.
    static let customPathLabel = "Custom Path..."

    /// Platform-appropriate placeholder hint for the manual `Device Path:` text field.
    static var defaultPathHint: String {
        #if os(Linux)
        return "/dev/ttyUSB0 or /dev/ttyACM0"
        #else
        return "/dev/cu.usbserial-... or /dev/cu.usbmodem..."
        #endif
    }

    let id: String
    let fieldLabel: String
    let emptyPlaceholder: String
    let unselectedPlaceholder: String
    let devices: [SerialPortDevice]
    let devicePath: Binding<String>
    let useCustomPath: Binding<Bool>
    let labelColX: Float
    let fieldWidth: Float
    let pickerWidth: Float?
    let pathFieldWidth: Float?
    let refreshWidth: Float
    let pathHint: String
    let trailingCaption: String?
    let onRefresh: () -> [SerialPortDevice]
    let onSubmit: (() -> Void)?

    init(
        id: String,
        fieldLabel: String = "USB Device:",
        emptyPlaceholder: String = "No USB serial devices detected",
        unselectedPlaceholder: String = "Select USB serial device...",
        devices: [SerialPortDevice],
        devicePath: Binding<String>,
        useCustomPath: Binding<Bool>,
        labelColX: Float,
        fieldWidth: Float,
        pickerWidth: Float? = nil,
        pathFieldWidth: Float? = nil,
        refreshWidth: Float = 72,
        pathHint: String = SerialDevicePicker.defaultPathHint,
        trailingCaption: String? = nil,
        onRefresh: @escaping () -> [SerialPortDevice],
        onSubmit: (() -> Void)? = nil
    ) {
        self.id = id
        self.fieldLabel = fieldLabel
        self.emptyPlaceholder = emptyPlaceholder
        self.unselectedPlaceholder = unselectedPlaceholder
        self.devices = devices
        self.devicePath = devicePath
        self.useCustomPath = useCustomPath
        self.labelColX = labelColX
        self.fieldWidth = fieldWidth
        self.pickerWidth = pickerWidth
        self.pathFieldWidth = pathFieldWidth
        self.refreshWidth = refreshWidth
        self.pathHint = pathHint
        self.trailingCaption = trailingCaption
        self.onRefresh = onRefresh
        self.onSubmit = onSubmit
    }

    /// Returns `true` when `"Custom Path..."` should be selected in the pop-up and the
    /// `Device Path:` input row should be revealed underneath.
    static func isCustomPathActive(
        path: String,
        devices: [SerialPortDevice],
        useCustomPath: Bool
    ) -> Bool {
        if useCustomPath {
            return true
        }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }
        return !devices.contains(where: { $0.path == trimmed || $0.path == path })
    }

    /// Computes the preview label displayed in the closed pop-up button.
    static func previewText(
        path: String,
        devices: [SerialPortDevice],
        useCustomPath: Bool,
        emptyPlaceholder: String,
        unselectedPlaceholder: String
    ) -> String {
        if isCustomPathActive(path: path, devices: devices, useCustomPath: useCustomPath) {
            return customPathLabel
        }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = devices.first(where: { $0.path == trimmed || $0.path == path }) {
            return match.displayLabel
        }
        return devices.isEmpty ? emptyPlaceholder : unselectedPlaceholder
    }

    @UIBuilder var body: Void {
        let currentPath = devicePath.value
        let trimmedPath = currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let customActive = Self.isCustomPathActive(
            path: currentPath,
            devices: devices,
            useCustomPath: useCustomPath.value
        )
        let preview = Self.previewText(
            path: currentPath,
            devices: devices,
            useCustomPath: useCustomPath.value,
            emptyPlaceholder: emptyPlaceholder,
            unselectedPlaceholder: unselectedPlaceholder
        )
        let comboW = pickerWidth ?? max(100, fieldWidth - refreshWidth - 8)

        Text(fieldLabel).alignTextToFramePadding()
        SameLine(offsetFromStartX: labelColX)
        SetNextItemWidth(comboW)
        Combo("##\(id)_picker", previewValue: preview) {
            if devices.isEmpty {
                Selectable(
                    emptyPlaceholder,
                    selected: .constant(false),
                    flags: ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                ) {}
            } else {
                ForEachIndex(devices.indices) { i in
                    let dev = devices[i]
                    let isSelected = !customActive && (dev.path == trimmedPath || dev.path == currentPath)
                    Selectable(dev.displayLabel, selected: .constant(isSelected)) {
                        useCustomPath.value = false
                        devicePath.value = dev.path
                    }
                }
            }
            Separator()
            Selectable(Self.customPathLabel, selected: .constant(customActive)) {
                if !customActive {
                    // Start empty when switching to Custom Path... so the user sees the path placeholder
                    devicePath.value = ""
                }
                useCustomPath.value = true
            }
        }
        SameLine(spacing: 8)
        Button("Refresh##\(id)_refresh", size: ImVec2(refreshWidth, 0)) {
            let updatedDevices = onRefresh()
            let afterTrimmed = devicePath.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !afterTrimmed.isEmpty && updatedDevices.contains(where: { $0.path == afterTrimmed }) {
                useCustomPath.value = false
            }
        }
        if let trailingCaption, !trailingCaption.isEmpty {
            SameLine(spacing: 10)
            Caption(trailingCaption).alignTextToFramePadding()
        }

        if customActive {
            let inputBinding = Binding<String>(
                get: { devicePath.value },
                set: { newValue in
                    // Latch custom mode while actively editing so clearing the field
                    // to type a replacement path never collapses the input mid-edit.
                    useCustomPath.value = true
                    devicePath.value = newValue
                }
            )
            Text("Device Path:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(pathFieldWidth ?? fieldWidth)
            if let onSubmit {
                InputTextWithHint("##\(id)_path", hint: pathHint, text: inputBinding)
                    .onSubmit(onSubmit)
            } else {
                InputTextWithHint("##\(id)_path", hint: pathHint, text: inputBinding)
            }
        }
    }
}
