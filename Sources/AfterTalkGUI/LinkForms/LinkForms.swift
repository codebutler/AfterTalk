// LinkForms.swift
// AfterTalkGUI
//
// What a person types to reach a network. Each kind of network has a file here with its fields, for the
// Server Address window and for AppleTalk Tools. What the kinds can do is in `AppleTalkLink`.

import AppleTalkCore
import Foundation
import SwiftImGui

/// The fields for one way to reach a server, in the Server Address window. They keep their values between openings.
@MainActor
protocol ServerAddressForm: AnyObject {
    /// In the "Connect using" menu.
    var title: String { get }
    /// Of all fields. The widest one of any form sets where the fields start.
    var labels: [String] { get }
    var caption: String { get }
    /// Fills in what is unset or no longer there, such as an interface.
    func update(from links: NetworkLinks)
    /// - Throws: What is missing or wrong, in words for the user.
    func server() throws(LinkFormProblem) -> ServerSelection
    @UIBuilder func fields(_ layout: AddressFieldLayout, state: AppState) -> Void
}

/// The fields for an AppleTalk network and the address of a server on it.
protocol AppleTalkAddressForm: ServerAddressForm {
    /// network.node.socket, as typed.
    var address: String { get set }
    func link() throws(LinkFormProblem) -> any AppleTalkLink
}

extension ServerAddressForm {
    func update(from links: NetworkLinks) {}
}

extension AppleTalkAddressForm {
    func server() throws(LinkFormProblem) -> ServerSelection {
        let link = try link()
        guard let address = try? PlatinumForm.parseAppleTalkAddress(address) else {
            throw LinkFormProblem("Enter a valid AppleTalk address (net.node.socket).")
        }
        return ServerSelection(name: address.description, transport: .appleTalk(link, address))
    }
}

/// The fields for one kind of network in the bar at the top of AppleTalk Tools.
@MainActor
protocol ToolNetworkForm: AnyObject {
    var title: String { get }
    /// Shows `link`, if it is of this kind.
    func show(_ link: any AppleTalkLink) -> Bool
    /// The user has chosen this kind in the menu.
    func wasChosen()
    /// - Throws: What is missing or wrong, in words for the user.
    func link(on links: NetworkLinks) throws(LinkFormProblem) -> any AppleTalkLink
    @UIBuilder func fields(state: AppState) -> Void
}

extension ToolNetworkForm {
    func wasChosen() {}
}

/// Why the fields name no network, in words for the user.
struct LinkFormProblem: Error {
    let message: String

    init(_ message: String) { self.message = message }
}

/// Reads typed text.
enum LinkFormText {
    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The port in `text`, or `usual` when it is empty.
    static func port(_ text: String, default usual: UInt16? = nil) -> UInt16? {
        let text = trimmed(text)
        if text.isEmpty { return usual }
        return UInt16(text).flatMap { $0 > 0 ? $0 : nil }
    }
}

/// Where the fields of the Server Address window stand.
struct AddressFieldLayout {
    let labelColX: Float
    let fieldWidth: Float
    let submit: () -> Void

    var rightEdgeX: Float { labelColX + fieldWidth }
}

/// A label and a text field of the Server Address window.
struct AddressField: Screen {
    let label: String
    let id: String
    let hint: String
    let text: Binding<String>
    let layout: AddressFieldLayout
    var width: Float?
    /// Whether typing starts here when the window opens.
    var isFirst = false

    @UIBuilder var body: Void {
        Text(label).alignTextToFramePadding()
        SameLine(offsetFromStartX: layout.labelColX)
        if isFirst, UI.isWindowAppearing {
            SetKeyboardFocusHere()
        }
        SetNextItemWidth(width ?? layout.fieldWidth)
        InputTextWithHint(id, hint: hint, text: text)
            .onSubmit(layout.submit)
    }
}
