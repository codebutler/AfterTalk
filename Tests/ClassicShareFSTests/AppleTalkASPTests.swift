import XCTest
@testable import AFPProtocol

final class AppleTalkASPTests: XCTestCase {
    func testASPUserBytesOpenSession() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0x20, version: 0x0100)
        XCTAssertEqual(userBytes >> 24, UInt32(ASPConstants.functionOpen))
    }

    func testATPControlBits() {
        let control = ATPConstants.requestControl(exactlyOnce: true)
        XCTAssertEqual(control & ATPConstants.controlMask, ATPConstants.requestControl)
        XCTAssertTrue((control & ATPConstants.exactlyOnceBit) != 0)
    }
}
