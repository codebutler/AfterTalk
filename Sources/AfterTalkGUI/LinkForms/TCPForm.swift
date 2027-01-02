// TCPForm.swift
// AfterTalkGUI
//
// The fields for AFP over TCP/IP.

import Foundation
import SwiftImGui

final class TCPAddressForm: ServerAddressForm {
    @State var host: String = ""
    @State var port: String = "548"

    let title = "TCP/IP"
    let labels = ["Server:", "Port:"]
    let caption = "Enter a server name or IP address for AFP over TCP/IP."

    func server() throws(LinkFormProblem) -> ServerSelection {
        let host = LinkFormText.trimmed(host)
        guard !host.isEmpty else { throw LinkFormProblem("Enter a server name or IP address.") }
        guard let port = LinkFormText.port(port, default: 548) else {
            throw LinkFormProblem("Enter a valid TCP port (1-65535).")
        }
        return ServerSelection(name: host, transport: .tcp(host: host, port: port))
    }

    @UIBuilder func fields(_ layout: AddressFieldLayout, state: AppState) -> Void {
        AddressField(
            label: "Server:", id: "##addr_tcp_host", hint: "192.168.1.10 or hostname", text: $host, layout: layout,
            isFirst: true
        )
        AddressField(label: "Port:", id: "##addr_tcp_port", hint: "548", text: $port, layout: layout, width: 84)
    }
}
