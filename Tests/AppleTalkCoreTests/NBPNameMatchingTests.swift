import Testing
@testable import AppleTalkCore

@Suite("Which network entity a typed name means")
struct NBPNameMatchingTests {
    private typealias Entity = (object: String, type: String, zone: String)
    private let entities: [Entity] = [
        ("Shared Mac", "AFPServer", "Lab"),
        ("Shared Mac", "AFPServer", "Office"),
        ("Printer", "LaserWriter", "Lab"),
    ]

    private func zone(of typed: String, localZone: String?) -> String? {
        NBPNameParser.parse(typed, defaultType: "AFPServer")
            .firstMatch(in: entities, localZone: localZone) { $0 }?.zone
    }

    @Test("A name with a zone never means the same name in another zone")
    func explicitZone() {
        #expect(zone(of: "Shared Mac@Office", localZone: "Lab") == "Office")
        #expect(zone(of: "shared mac@lab", localZone: "Office") == "Lab")
        #expect(zone(of: "Shared Mac@Warehouse", localZone: "Lab") == nil)
    }

    @Test("A name without a zone means the local one first, then any other")
    func noZone() {
        #expect(zone(of: "Shared Mac", localZone: "Office") == "Office")
        #expect(zone(of: "Shared Mac", localZone: "Warehouse") == "Lab")
        #expect(zone(of: "Printer", localZone: "Lab") == nil)
    }
}
