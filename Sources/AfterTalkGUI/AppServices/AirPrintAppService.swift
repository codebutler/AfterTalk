// AirPrintAppService.swift
// AfterTalkGUI

/// The AirPrint bridge, which shares vintage printers with modern devices. ``PrintSharingService`` runs
/// it beside the virtual printers, but it is turned on and off by itself.
final class AirPrintAppService: AppService {
    private let printing: PrintSharingService

    init(printing: PrintSharingService) { self.printing = printing }

    var isRunning: Bool { printing.isAirPrintRunning }
    var isStarting: Bool { printing.isAirPrintStarting }
    var hasError: Bool { !printing.airPrintErrorMessage.isEmpty }
    var nameInQuitAlert: String? { "AirPrint Bridge" }

    func startAtLaunch(in app: AppState) {
        guard printing.autoStartAirPrint, printing.enableAirPrintBridge, !isRunning, !isStarting else { return }
        printing.startAirPrintBridge(on: app.serviceNetworks)
    }

    func stop(persistStop: Bool) { printing.stopAirPrintBridge(persistStop: persistStop) }
}
