// AETEDecoderTests.swift
// PPCToolboxTests
//
// Unit tests for Classic Mac OS 'aete' scripting dictionary binary decoding
// and encoding (Inside Macintosh: IAC Ch. 8 & Apple AEUserTermTypes.r).

import Foundation
import Testing
@testable import PPCToolbox

private typealias AEDesc = PPCToolbox.AEDesc
private typealias AppleEvent = PPCToolbox.AppleEvent

@Suite("'aete' Scripting Dictionary Codec")
struct AETEDecoderTests {
    @Test func builtinFinderAndSimpleTextDictionariesRoundTrip() throws {
        for original in [PPCBuiltinDictionaries.finder, PPCBuiltinDictionaries.simpleText] {
            let encoded = AETEDecoder.encode(original)
            let decoded = try AETEDecoder.decode(encoded)
            #expect(decoded == original)
        }
    }

    @Test func handCraftedAETEBinaryVerifiesWordAlignmentRules() throws {
        // Hand-assemble a binary 'aete' resource specifically exercising the AEUserTermTypes.r
        // quirk: consecutive pstrings (suiteName + suiteDesc, eventName + eventDesc) have NO
        // align-word between them — only ONE align-word after the second pstring!
        var raw = Data()

        // Header (8B): v1.0, language=0, script=0, suiteCount=1
        raw.append(contentsOf: [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01])

        // Suite: name="Odd" (1+3=4B, even) + desc="Hi!" (1+3=4B, total=8B even -> 0 pad!)
        // Then let's test an event with name="Go" (1+2=3B, ODD) + desc="Run" (1+3=4B, total=7B ODD -> 1 pad!)
        raw.append(3); raw.append(contentsOf: "Odd".utf8)
        raw.append(3); raw.append(contentsOf: "Hi!".utf8)
        // Offset is 8 + 4 + 4 = 16 (even) -> no pad
        raw.append(contentsOf: "test".utf8) // suiteID
        raw.append(contentsOf: [0x00, 0x01, 0x00, 0x02]) // level=1, version=2

        // eventCount = 1
        raw.append(contentsOf: [0x00, 0x01])
        // eventName = "Go" (3B, odd offset!) immediately followed by eventDesc = "Run" (4B) -> 7B total -> 1 pad!
        raw.append(2); raw.append(contentsOf: "Go".utf8)
        raw.append(3); raw.append(contentsOf: "Run".utf8)
        raw.append(0x00) // align word!
        raw.append(contentsOf: "test".utf8) // eventClass
        raw.append(contentsOf: "go!!".utf8) // eventID
        // reply: type 'TEXT', desc "Ok" (3B -> 1 pad), flags 0xC000 (optional + list)
        raw.append(contentsOf: "TEXT".utf8)
        raw.append(2); raw.append(contentsOf: "Ok".utf8)
        raw.append(0x00) // align word
        raw.append(contentsOf: [0xC0, 0x00])
        // directParam: type 'null', desc "" (1B -> 1 pad), flags 0x0000
        raw.append(contentsOf: "null".utf8)
        raw.append(0); raw.append(0x00) // align word
        raw.append(contentsOf: [0x00, 0x00])
        // otherParamCount = 1
        raw.append(contentsOf: [0x00, 0x01])
        raw.append(4); raw.append(contentsOf: "mode".utf8); raw.append(0x00) // 5B -> align word
        raw.append(contentsOf: "mode".utf8) // keyword
        raw.append(contentsOf: "enum".utf8) // type
        raw.append(1); raw.append(contentsOf: "M".utf8) // 2B -> even, no pad
        raw.append(contentsOf: [0xA0, 0x00]) // optional + enumerated

        // classCount = 0, comparisonOpCount = 1, enumCount = 1
        raw.append(contentsOf: [0x00, 0x00]) // classes
        raw.append(contentsOf: [0x00, 0x01]) // comparisonOps
        raw.append(6); raw.append(contentsOf: "equals".utf8); raw.append(0x00) // 7B -> pad
        raw.append(contentsOf: "=   ".utf8)
        raw.append(2); raw.append(contentsOf: "eq".utf8); raw.append(0x00) // 3B -> pad

        raw.append(contentsOf: [0x00, 0x01]) // enumerations
        raw.append(contentsOf: "mdEn".utf8)
        raw.append(contentsOf: [0x00, 0x01]) // 1 enumerator
        raw.append(4); raw.append(contentsOf: "fast".utf8); raw.append(0x00) // 5B -> pad
        raw.append(contentsOf: "FAST".utf8)
        raw.append(0); raw.append(0x00) // 1B -> pad

        let decoded = try AETEDecoder.decode(raw)
        #expect(decoded.majorVersion == 1)
        #expect(decoded.suites.count == 1)
        let suite = try #require(decoded.suites.first)
        #expect(suite.name == "Odd")
        #expect(suite.description == "Hi!")
        #expect(suite.suiteID == "test")
        #expect(suite.level == 1 && suite.version == 2)

        let ev = try #require(suite.events.first)
        #expect(ev.name == "Go")
        #expect(ev.description == "Run")
        #expect(ev.eventID == "go!!")
        #expect(ev.reply.isOptional && ev.reply.isList)
        #expect(ev.parameters.count == 1)
        #expect(ev.parameters[0].name == "mode")
        #expect(ev.parameters[0].isOptional && ev.parameters[0].isEnumerated)

        #expect(suite.comparisonOps.count == 1)
        #expect(suite.comparisonOps[0].name == "equals")
        #expect(suite.enumerations.count == 1)
        #expect(suite.enumerations[0].enumerators[0].enumeratorID == "FAST")
    }

    @Test func decodeFromGetAETEReplySupportsSingleAndListDescriptors() throws {
        let req = AppleEvent.getAETE(languageCode: 0, returnID: 5)
        let finderBlob = AETEDecoder.encode(PPCBuiltinDictionaries.finder)
        let textBlob = AETEDecoder.encode(PPCBuiltinDictionaries.simpleText)

        let singleReply = AppleEvent.reply(to: req, directObject: .aete(finderBlob))
        let singleDecoded = try AETEDecoder.decodeFromReply(singleReply)
        #expect(singleDecoded == [PPCBuiltinDictionaries.finder])

        let listReply = AppleEvent.reply(to: req, directObject: .list([.aete(finderBlob), .aete(textBlob)]))
        let listDecoded = try AETEDecoder.decodeFromReply(listReply)
        #expect(listDecoded == [PPCBuiltinDictionaries.finder, PPCBuiltinDictionaries.simpleText])

        let summary = PPCBuiltinDictionaries.finder.formattedSummary()
        #expect(summary.contains("Finder Suite"))
        #expect(summary.contains("'fndr'/'rest'"))
        #expect(summary.contains("disk"))
    }
}
