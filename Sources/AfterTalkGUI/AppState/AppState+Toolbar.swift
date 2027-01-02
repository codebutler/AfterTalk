// AppState+Toolbar.swift
// AfterTalkGUI
//
// The services on the toolbar and in the menu of the menu bar icon, and which of them the user pinned.

import Foundation
import AfterTalkClient
import SwiftImGui

extension AppState {
    // MARK: - Customize Toolbar Window

    func openCustomizeToolbarDialog() {
        showCustomizeToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.customizeToolbar)
    }

    // MARK: - Pinned Toolbar Services Persistence

    /// The services that are pinned until the user chooses others.
    var defaultPinnedToolbarServices: Set<ToolbarServiceButton> {
        Set(toolbarServices.map(\.button).filter(\.isPinnedByDefault))
    }

    private func savePinnedToolbarServices() {
        ToolbarServiceButton.savePinned(toolbarServices.map(\.button).filter(pinnedToolbarServices.contains))
    }

    func isToolbarServicePinned(_ service: ToolbarServiceButton) -> Bool {
        pinnedToolbarServices.contains(service)
    }

    func setToolbarServicePinned(_ service: ToolbarServiceButton, pinned: Bool) {
        if pinned {
            pinnedToolbarServices.insert(service)
        } else {
            pinnedToolbarServices.remove(service)
        }
        savePinnedToolbarServices()
    }

    /// Unions `services` into the persisted pinned set (called when the Setup Assistant finishes).
    func pinToolbarServices(_ services: Set<ToolbarServiceButton>) {
        guard !services.isEmpty else { return }
        pinnedToolbarServices.formUnion(services)
        savePinnedToolbarServices()
    }

    func resetPinnedToolbarServicesToDefaults() {
        pinnedToolbarServices = defaultPinnedToolbarServices
        savePinnedToolbarServices()
    }

    /// The service of a button.
    func service(for button: ToolbarServiceButton) -> (any ToolbarService)? {
        toolbarServices.first { $0.button == button }
    }

    typealias VisibleService = (service: any ToolbarService, state: ToolbarServiceRuntimeState)

    /// What the toolbar and the menu bar icon show: the services that the user pinned, and those that are
    /// on or need attention.
    var visibleToolbarServices: [VisibleService] {
        toolbarServices.map { (service: $0, state: $0.runtimeState(in: self)) }
            .filter { pinnedToolbarServices.contains($0.service.button) || $0.state.shouldAutoShow }
    }
}
