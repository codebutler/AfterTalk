// AirPrintAppService.swift
// AfterTalkGUI

/// The AirPrint bridge, which shares vintage printers with modern devices. ``PrintSharingService`` runs
/// it beside the virtual printers, but it is turned on and off by itself.
final class AirPrintAppService: AppService, Sendable {
    let printing: PrintSharingService

    init(printing: PrintSharingService) { self.printing = printing }

    var isRunning: Bool { printing.isAirPrintRunning }
    var isStarting: Bool { printing.isAirPrintStarting }
    var errorMessage: String { printing.airPrintErrorMessage }
    var hasError: Bool { !errorMessage.isEmpty }
    var nameInQuitAlert: String? { "AirPrint Bridge" }

    func startAtLaunch(in app: AppState) {
        guard printing.autoStartAirPrint, printing.canStartAirPrintBridge, !isRunning, !isStarting else { return }
        printing.startAirPrintBridge(on: app.serviceNetworks)
    }

    func stopForQuitting() { printing.stopAirPrintBridge(persistStop: false) }
}
