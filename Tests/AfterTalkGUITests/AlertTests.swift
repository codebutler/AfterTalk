import SwiftImGui
import Testing
@testable import AfterTalkGUI

/// Every alert gets its buttons from `Alert`, so a stray Return can't start something that loses data.
@MainActor
@Suite struct AlertTests {
    @Test func cancelIsTheDefaultButtonBesideAnAction() {
        let alert = Alert(
            icon: .caution,
            message: "Delete \"Read Me\"?",
            action: Alert.Action(title: "Delete") {},
            dismiss: {}
        )
        #expect(alert.buttons.map(\.title) == ["Delete", "Cancel"])
        #expect(alert.buttons.map(\.isDefault) == [false, true])
    }

    @Test func aNoticeHasOnlyOK() {
        let alert = Alert(icon: .stop, message: "The server closed the connection.", dismiss: {})
        #expect(alert.buttons.map(\.title) == ["OK"])
        #expect(alert.buttons.map(\.isDefault) == [true])
    }
}
