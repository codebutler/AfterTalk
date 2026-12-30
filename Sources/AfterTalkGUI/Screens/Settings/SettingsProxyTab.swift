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
    // MARK: - Pane 6: Retro Proxy & TLS Bridge

    @UIBuilder func renderProxyHeader(width: Float) -> Void {
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if proxy.isAnyRunning {
            title = "Retro Proxy is on."
            var parts: [String] = []
            if proxy.isHTTPRunning {
                parts.append("HTTP :\(proxy.httpBoundPort) (\(proxy.currentTransformMode.shortLabel))")
            }
            if proxy.isTLSRunning {
                parts.append("TLS (\(PlatinumForm.plural(proxy.tlsActiveListeners, "port")))")
            }
            let totalBytes = Int64(min(proxy.httpTotalBytes &+ proxy.tlsTotalBytes, UInt64(Int64.max)))
            parts.append(Formatters.formatSize(totalBytes))
            subtitle = parts.joined(separator: ", ")
            control = .running { [self] in proxy.stopAll() }
        } else if proxy.isAnyStarting {
            title = "Starting Retro Proxy..."
            subtitle = "Starting Retro HTTP Proxy and/or TLS Bridge..."
            control = .starting { [self] in proxy.stopAll() }
        } else {
            title = "Retro Proxy is off."
            subtitle = "Terminates TLS 1.2/1.3 upstream for Classic Mac web, mail, and IRC apps."
            control = .stopped(canStart: proxy.canStartAny) { [self] in
                proxy.startEnabled()
            }
        }

        renderPaneHeader(
            id: "proxy",
            icon: SystemIconTextures.shared.proxy32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Proxy Activity") { [self] in
                appState.openRetroProxyLogWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderProxyBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Listen:", "Mode:", "Date Pin:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let locked = proxy.isAnyRunning || proxy.isAnyStarting

        // Group 1: Retro HTTP Proxy
        PlatinumGroupBox("Retro HTTP Proxy", width: width) { [self] in
            BeginDisabled(locked) { [self] in
                let enableHTTPBinding = Binding<Bool>(
                    get: { proxy.enableHTTPProxy },
                    set: { proxy.enableHTTPProxy = $0; proxy.persistConfig() }
                )
                Checkbox("Enable Retro HTTP Proxy (plain HTTP to TLS 1.2/1.3 upstream)", value: enableHTTPBinding)

                BeginDisabled(!proxy.enableHTTPProxy) { [self] in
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
            }

            BeginDisabled(!proxy.enableHTTPProxy) { [self] in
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
                    let maxYear = WaybackDateComponents.defaultMaxYear
                    let parsed = WaybackDateComponents.parse(proxy.waybackDate, maxYear: maxYear)
                    let dayItems = WaybackDateComponents.paddedDays(year: parsed.year, month: parsed.month)
                    let dayCount = dayItems.count
                    let yearRange = Array(WaybackDateComponents.minYear...maxYear)
                    let yearItems = yearRange.map(String.init)

                    let yearBinding = Binding<Int32>(
                        get: { Int32(parsed.year - WaybackDateComponents.minYear) },
                        set: { newIdx in
                            let idx = min(max(Int(newIdx), 0), yearRange.count - 1)
                            let updated = WaybackDateComponents(
                                year: yearRange[idx],
                                month: parsed.month,
                                day: parsed.day,
                                maxYear: maxYear
                            )
                            proxy.waybackDate = updated.yyyymmdd
                            proxy.persistConfig()
                        }
                    )
                    let monthBinding = Binding<Int32>(
                        get: { Int32(parsed.month - 1) },
                        set: { newIdx in
                            let newMonth = min(max(Int(newIdx) + 1, 1), 12)
                            let updated = WaybackDateComponents(
                                year: parsed.year,
                                month: newMonth,
                                day: parsed.day,
                                maxYear: maxYear
                            )
                            proxy.waybackDate = updated.yyyymmdd
                            proxy.persistConfig()
                        }
                    )
                    let dayBinding = Binding<Int32>(
                        get: { Int32(parsed.day - 1) },
                        set: { newIdx in
                            let newDay = min(max(Int(newIdx) + 1, 1), dayCount)
                            let updated = WaybackDateComponents(
                                year: parsed.year,
                                month: parsed.month,
                                day: newDay,
                                maxYear: maxYear
                            )
                            proxy.waybackDate = updated.yyyymmdd
                            proxy.persistConfig()
                        }
                    )

                    Text("Date Pin:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Combo(
                        "##proxy_wayback_year",
                        currentItem: yearBinding,
                        items: yearItems
                    )
                    .itemWidth(80)
                    SameLine(spacing: 4)
                    Text("-").alignTextToFramePadding()
                    SameLine(spacing: 4)
                    Combo(
                        "##proxy_wayback_month",
                        currentItem: monthBinding,
                        items: WaybackDateComponents.paddedMonths
                    )
                    .itemWidth(60)
                    SameLine(spacing: 4)
                    Text("-").alignTextToFramePadding()
                    SameLine(spacing: 4)
                    Combo(
                        "##proxy_wayback_day",
                        currentItem: dayBinding,
                        items: dayItems
                    )
                    .itemWidth(60)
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
            }

            renderPaneError(proxy.httpErrorMessage)
        }

        Spacing()

        // Group 2: Retro TLS Bridge (Mini stunnel)
        let tlsErrorReserve: Float = proxy.tlsErrorMessage.isEmpty ? 0 : 24
        // TLS Bridge box chrome + checkbox (~60) + add/remove row (~30) + ClassicSoftwareLinks (~24)
        let tlsRulesTableH = max(114, (UI.contentRegionAvail.y - 114 - tlsErrorReserve).rounded(.down))

        PlatinumGroupBox("Retro TLS Bridge", width: width) { [self] in
            BeginDisabled(locked) { [self] in
                let enableTLSBinding = Binding<Bool>(
                    get: { proxy.enableTLSBridge },
                    set: { proxy.enableTLSBridge = $0; proxy.persistConfig() }
                )
                Checkbox("Enable Retro TLS Bridge (IRC, POP3, IMAP, SMTP, Usenet)", value: enableTLSBinding)
            }

            BeginDisabled(!proxy.enableTLSBridge) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##proxy_tls_rules",
                        columns: 4,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, tlsRulesTableH)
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
                            let rowTextCol = UI.platinumRowTextColor(selected: isSelected)
                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            BeginDisabled(locked) { [self] in
                                let onBinding = Binding<Bool>(
                                    get: { i < proxy.tlsRules.count ? proxy.tlsRules[i].enabled : false },
                                    set: { proxy.toggleRuleEnabled(at: i, enabled: $0) }
                                )
                                Checkbox("##rule_on_\(i)", value: onBinding)
                            }

                            TableNextColumn()
                            AlignTextToFramePadding()
                            Selectable(
                                ":\(rule.localPort)##rule_row_\(i)",
                                selected: .constant(isSelected),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue
                                )
                            ) {
                                proxy.selectedRuleIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                            .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))

                            TableNextColumn()
                            Text(rule.remoteEndpoint)
                                .alignTextToFramePadding()
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text(rule.startTLS.shortLabel)
                                .alignTextToFramePadding()
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()

                BeginDisabled(locked) { [self] in
                    Button("Add...##tls_add", size: ImVec2(76, 0)) { [self] in
                        proxy.openAddRuleModal()
                    }
                    SameLine(spacing: 8)
                    let canRemove = proxy.selectedRuleIndex >= 0 && Int(proxy.selectedRuleIndex) < proxy.tlsRules.count
                    BeginDisabled(!canRemove) { [self] in
                        Button("Remove##tls_rm", size: ImVec2(74, 0)) { [self] in
                            proxy.removeSelectedRule()
                        }
                    }
                }
            }

            renderProxyAddRuleModal()
            renderPaneError(proxy.tlsErrorMessage)
        }

        renderBottomSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "Netscape 4", url: "https://macintoshgarden.org/apps/netscape-communicator-4x"),
                ExternalLinkItem(label: "Classilla", url: "https://macintoshgarden.org/apps/classilla"),
                ExternalLinkItem(label: "Eudora", url: "https://macintoshgarden.org/apps/eudora-pro-4"),
                ExternalLinkItem(label: "Ircle", url: "https://macintoshgarden.org/apps/ircle-3"),
            ]
        )
    }

    // MARK: - Add TLS Bridge Rule Modal

    @UIBuilder private func renderProxyAddRuleModal() -> Void {
        OpenPopupTrigger("Add TLS Bridge Rule###proxy_add_rule_modal", trigger: proxy.$showAddRuleModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Add TLS Bridge Rule###proxy_add_rule_modal", flags: modalFlags) { [self] in
            let modalW: Float = 420
            let lblX = PlatinumForm.labelColumnX(
                labels: ["Preset:", "Local Port:", "Remote Endpoint:", "Mode:"],
                startX: PlatinumForm.windowPadX,
                gap: 10
            )
            let fldW = max(180, PlatinumForm.windowPadX + modalW - lblX)

            let presetItems = ["Custom"] + TLSBridgePreset.allCases.map(\.displayName)
            let presetBinding = Binding<Int32>(
                get: { proxy.draftPresetIndex },
                set: { newIdx in
                    guard newIdx != proxy.draftPresetIndex else { return }
                    proxy.applyDraftPreset(index: newIdx)
                }
            )
            Text("Preset:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            Combo("##tls_modal_preset", currentItem: presetBinding, items: presetItems)
                .itemWidth(fldW)

            let draftPortBinding = Binding<String>(
                get: { proxy.draftLocalPort },
                set: {
                    proxy.draftLocalPort = String($0.filter(\.isNumber).prefix(5))
                    proxy.draftPresetIndex = 0
                }
            )
            Text("Local Port:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            SetNextItemWidth(92)
            InputTextWithHint("##tls_modal_port", hint: "6667", text: draftPortBinding)

            let draftRemoteBinding = Binding<String>(
                get: { proxy.draftRemoteEndpoint },
                set: {
                    proxy.draftRemoteEndpoint = $0
                    proxy.draftPresetIndex = 0
                }
            )
            Text("Remote Endpoint:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            SetNextItemWidth(fldW)
            InputTextWithHint("##tls_modal_remote", hint: "irc.libera.chat:6697", text: draftRemoteBinding)

            Text("Mode:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            Combo(
                "##tls_modal_mode",
                currentItem: proxy.$draftStartTLSIndex,
                items: STARTTLSProtocol.allCases.map(\.shortLabel)
            )
            .itemWidth(140)

            Spacing()
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) { [self] in
                        proxy.showAddRuleModal = false
                        CloseCurrentPopup.now()
                    },
                    DialogButton("Add", minWidth: 80, enabled: proxy.canAddDraftRule, isDefault: true) { [self] in
                        proxy.addDraftRule()
                        proxy.showAddRuleModal = false
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalW
            )
        }
    }

}
