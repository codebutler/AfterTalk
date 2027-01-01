import Foundation
import Testing
import Utilities

@Suite("Lists with entries from different senders")
struct ReadableElementsTests {
    private struct Person: Decodable, Equatable {
        let name: String
        let version: Int8
    }

    @Test("An entry that can't be read does not cost the others")
    func skipsUnreadable() throws {
        let json = #"[{"name":"a","version":1},{"name":7,"version":1},{"name":"b","version":1000},null,[],{"name":"c","version":2}]"#
        let people = try JSONDecoder().decode(ReadableElements<Person>.self, from: Data(json.utf8)).elements
        #expect(people == [Person(name: "a", version: 1), Person(name: "c", version: 2)])
    }

    @Test("Something else than a list is an error")
    func notAList() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ReadableElements<Person>.self, from: Data(#"{"name":"a"}"#.utf8))
        }
    }
}
