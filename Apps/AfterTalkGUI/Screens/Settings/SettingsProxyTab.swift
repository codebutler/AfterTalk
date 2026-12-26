// SettingsProxyTab.swift
// AfterTalkGUI
//
// Settings Tab 6: Retro HTTP Proxy & TLS Downgrade Bridge.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Tab 6: Retro Proxy & TLS Bridge

    @UIBuilder func renderProxyTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Listen:", "Mode:", "Date Pin:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let btnW: Float = 84

        // Group 1: Retro HTTP Proxy
        PlatinumGroupBox("Retro HTTP Proxy", width: tabInnerWidth) { [self] in
            Group {
                if proxy.isHTTPRunning {
                    Text("HTTP Proxy is on (:\(proxy.httpBoundPort)).")
                    let totalBytes = Int64(min(proxy.httpTotalBytes, UInt64(Int64.max)))
                    Caption(
                        "\(proxy.currentTransformMode.shortLabel) · \(PlatinumForm.plural(Int(proxy.httpTotalRequests), "request")) · \(Formatters.formatSize(totalBytes))"
                    )
                } else if proxy.isHTTPStarting {
                    Text("Starting HTTP Proxy...")
                    Caption(proxy.httpStatusMessage)
                } else {
                    Text("HTTP Proxy is off.")
                    Caption("Terminates TLS 1.2/1.3 upstream and serves plain HTTP to Classic Mac browsers.")
                }
            }

            SameLine(offsetFromStartX: boxInnerWidth - btnW)
            if proxy.isHTTPRunning {
                Button("Stop##http_proxy_stop", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopHTTPProxy()
                }
            } else if proxy.isHTTPStarting {
                Button("Cancel##http_proxy_cancel", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopHTTPProxy()
                }
            } else {
                let canStartHTTP = proxy.parsedHTTPPort != nil &&
                    (proxy.currentTransformMode != .wayback || proxy.isWaybackDateValid)
                BeginDisabled(!canStartHTTP) { [self] in
                    Button("Start##http_proxy_start", size: ImVec2(btnW, 0)) { [self] in
                        proxy.startHTTPProxy()
                    }
                }
            }

            Spacing()

            BeginDisabled(proxy.isHTTPRunning || proxy.isHTTPStarting) { [self] in
                let hostBinding = Binding<String>(
                    get: { proxy.httpBindHost },
                    set: { proxy.httpBindHost = $0; proxy.persistConfig() }
                )
                let portBinding = Binding<String>(
                    get: { proxy.httpPort },
                    set: { proxy.httpPort = String($0.filter(\.isNumber).prefix(5)); proxy.persistConfig() }
                )
                let portLabelW = UI.calcTextSize("Port:").x
                let hostW = max(120, fieldWidth - portLabelW - 86)

                Text("Listen:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(hostW)
                InputText("##proxy_bind_host", text: hostBinding)
                SameLine(spacing: 12)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(68)
                InputText("##proxy_http_port", text: portBinding)
            }

            let modeBinding = Binding<Int32>(
                get: { proxy.transformModeIndex },
                set: { proxy.transformModeIndex = $0; proxy.persistConfig() }
            )
            Text("Mode:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Combo(
                "##proxy_mode",
                currentItem: modeBinding,
                items: RetroTransformMode.allCases.map(\.displayLabel)
            )
            .itemWidth(fieldWidth)

            if proxy.currentTransformMode == .wayback {
                let dateBinding = Binding<String>(
                    get: { proxy.waybackDate },
                    set: { proxy.waybackDate = String($0.filter(\.isNumber).prefix(14)); proxy.persistConfig() }
                )
                Text("Date Pin:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(110)
                InputTextWithHint("##proxy_wayback_date", hint: "YYYYMMDD", text: dateBinding)
                SameLine(spacing: 8)
                if proxy.isWaybackDateValid {
                    Caption("Routes via web.archive.org (id_ raw archive)").alignTextToFramePadding()
                } else {
                    Text("Enter YYYYMMDD (e.g. 19991231)")
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                        .alignTextToFramePadding()
                }
            } else {
                let upgradeBinding = Binding<Bool>(
                    get: { proxy.upgradeHTTPToHTTPS },
                    set: { proxy.upgradeHTTPToHTTPS = $0; proxy.persistConfig() }
                )
                Checkbox("Upgrade HTTP to HTTPS upstream", value: upgradeBinding)
                if proxy.currentTransformMode == .retro {
                    let transcodeBinding = Binding<Bool>(
                        get: { proxy.transcodeModernImages },
                        set: { proxy.transcodeModernImages = $0; proxy.persistConfig() }
                    )
                    SameLine(spacing: 18)
                    Checkbox("Transcode WebP/AVIF/PNG", value: transcodeBinding)
                }
            }

            if !proxy.httpErrorMessage.isEmpty {
                Text(proxy.httpErrorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Group 2: Retro TLS Bridge (Mini stunnel)
        PlatinumGroupBox("Retro TLS Bridge", width: tabInnerWidth) { [self] in
            Group {
                if proxy.isTLSRunning {
                    Text("TLS Bridge is on.")
                    let totalBytes = Int64(min(proxy.tlsTotalBytes, UInt64(Int64.max)))
                    Caption(
                        "\(PlatinumForm.plural(proxy.tlsActiveListeners, "port")) · \(PlatinumForm.plural(proxy.tlsActiveSessions, "active session")) · \(Formatters.formatSize(totalBytes))"
                    )
                } else if proxy.isTLSStarting {
                    Text("Starting TLS Bridge...")
                    Caption(proxy.tlsStatusMessage)
                } else {
                    Text("TLS Bridge is off.")
                    Caption("Forwards classic IRC, POP3, IMAP, SMTP, and Usenet clients to TLS servers.")
                }
            }

            SameLine(offsetFromStartX: boxInnerWidth - btnW)
            if proxy.isTLSRunning {
                Button("Stop##tls_bridge_stop", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopTLSBridge()
                }
            } else if proxy.isTLSStarting {
                Button("Cancel##tls_bridge_cancel", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopTLSBridge()
                }
            } else {
                BeginDisabled(proxy.enabledTLSRuleCount == 0) { [self] in
                    Button("Start##tls_bridge_start", size: ImVec2(btnW, 0)) { [self] in
                        proxy.startTLSBridge()
                    }
                }
            }

            Spacing()

            ListFontScope { [self] in
                Table(
                    "##proxy_tls_rules",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 92)
                ) { [self] in
                    TableSetupColumn("On", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 30)
                    TableSetupColumn("Local", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                    TableSetupColumn("Remote Endpoint", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                    TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<proxy.tlsRules.count) { i in
                        let rule = proxy.tlsRules[i]
                        let isSelected = (proxy.selectedRuleIndex == Int32(i))
                        TableNextRow()

                        TableNextColumn()
                        BeginDisabled(proxy.isTLSRunning || proxy.isTLSStarting) { [self] in
                            let onBinding = Binding<Bool>(
                                get: { i < proxy.tlsRules.count ? proxy.tlsRules[i].enabled : false },
                                set: { proxy.toggleRuleEnabled(at: i, enabled: $0) }
                            )
                            Checkbox("##rule_on_\(i)", value: onBinding)
                        }

                        TableNextColumn()
                        Selectable(":\(rule.localPort)##rule_row_\(i)", selected: .constant(isSelected),
                                   flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)) {
                            proxy.selectedRuleIndex = Int32(i)
                        }

                        TableNextColumn()
                        if isSelected {
                            Text(rule.remoteEndpoint)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(rule.remoteEndpoint)
                        }

                        TableNextColumn()
                        if isSelected {
                            Text(rule.startTLS.shortLabel)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(rule.startTLS.shortLabel)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()

            BeginDisabled(proxy.isTLSRunning || proxy.isTLSStarting) { [self] in
                let draftPortBinding = Binding<String>(
                    get: { proxy.draftLocalPort },
                    set: { proxy.draftLocalPort = String($0.filter(\.isNumber).prefix(5)) }
                )
                let addW: Float = 50
                let remW: Float = 66
                let presetW: Float = 84
                let modeW: Float = 94
                let portW: Float = 56
                let remoteW = max(90, boxInnerWidth - portW - modeW - addW - remW - presetW - 30)

                SetNextItemWidth(portW)
                InputTextWithHint("##tls_draft_port", hint: "Port", text: draftPortBinding)
                SameLine(spacing: 6)
                SetNextItemWidth(remoteW)
                InputTextWithHint("##tls_draft_remote", hint: "host:port", text: proxy.$draftRemoteEndpoint)
                SameLine(spacing: 6)
                Combo(
                    "##tls_draft_mode",
                    currentItem: proxy.$draftStartTLSIndex,
                    items: STARTTLSProtocol.allCases.map(\.shortLabel)
                )
                .itemWidth(modeW)
                SameLine(spacing: 6)
                BeginDisabled(!proxy.canAddDraftRule) { [self] in
                    Button("Add##tls_add", size: ImVec2(addW, 0)) { [self] in
                        proxy.addDraftRule()
                    }
                }
                SameLine(spacing: 6)
                let canRemove = proxy.selectedRuleIndex >= 0 && Int(proxy.selectedRuleIndex) < proxy.tlsRules.count
                BeginDisabled(!canRemove) { [self] in
                    Button("Remove##tls_rm", size: ImVec2(remW, 0)) { [self] in
                        proxy.removeSelectedRule()
                    }
                }
                SameLine(spacing: 6)
                SetNextItemWidth(presetW)
                Combo("##tls_presets", previewValue: "Presets") { [self] in
                    ForEachIndex(TLSBridgePreset.allCases.indices) { i in
                        let preset = TLSBridgePreset.allCases[i]
                        Selectable(preset.displayName, selected: .constant(false)) {
                            proxy.addPreset(preset)
                        }
                    }
                }
            }

            if !proxy.tlsErrorMessage.isEmpty {
                Text(proxy.tlsErrorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Footer row: Classic Mac software links on left, dedicated Connection Log window button on right
        ClassicSoftwareLinks(
            prefix: "Classic Mac internet apps:",
            links: [
                ExternalLinkItem(label: "Netscape 4", url: "https://macintoshgarden.org/apps/netscape-communicator-4x"),
                ExternalLinkItem(label: "Classilla", url: "https://macintoshgarden.org/apps/classilla"),
                ExternalLinkItem(label: "Eudora", url: "https://macintoshgarden.org/apps/eudora-pro-4"),
                ExternalLinkItem(label: "Ircle", url: "https://macintoshgarden.org/apps/ircle-3"),
            ]
        )

        let logBtnW: Float = 132
        SameLine(offsetFromStartX: tabInnerWidth - logBtnW)
        Button("Connection Log...", size: ImVec2(logBtnW, 0)) { [self] in
            appState.openRetroProxyLogWindow()
        }
    }

}
