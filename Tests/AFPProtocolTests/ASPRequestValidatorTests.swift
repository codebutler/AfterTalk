// ASPRequestValidatorTests.swift
// AfterTalk Tests
//
// Tests for ASP request validation functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("ASP Request Validator Tests")
struct ASPRequestValidatorTests {

    // MARK: - Helper to build user bytes

    /// Build user bytes from function code, session ID, and sequence number
    private func makeUserBytes(
        functionCode: UInt8,
        sessionID: UInt8 = 0,
        sequence: UInt16 = 0
    ) -> UInt32 {
        return (UInt32(functionCode) << 24) |
               (UInt32(sessionID) << 16) |
               UInt32(sequence)
    }

    // MARK: - validate() Tests

    @Suite("Validation")
    struct ValidationTests {

        private func makeUserBytes(
            functionCode: UInt8,
            sessionID: UInt8 = 0,
            sequence: UInt16 = 0
        ) -> UInt32 {
            return (UInt32(functionCode) << 24) |
                   (UInt32(sessionID) << 16) |
                   UInt32(sequence)
        }

        @Test("Valid closeSession request")
        func validCloseSession() {
            let userBytes = makeUserBytes(functionCode: 1, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .closeSession, sessionID: 0x42))
        }

        @Test("Valid command request")
        func validCommand() {
            let userBytes = makeUserBytes(functionCode: 2, sessionID: 0x10, sequence: 0x1234)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .command, sessionID: 0x10))
        }

        @Test("Valid getStatus request")
        func validGetStatus() {
            let userBytes = makeUserBytes(functionCode: 3)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .getStatus, sessionID: 0))
        }

        @Test("Valid openSession request")
        func validOpenSession() {
            let userBytes = makeUserBytes(functionCode: 4, sessionID: 0xAB)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .openSession, sessionID: 0xAB))
        }

        @Test("Valid tickle request")
        func validTickle() {
            let userBytes = makeUserBytes(functionCode: 5, sessionID: 0x55)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .tickle, sessionID: 0x55))
        }

        @Test("Valid write request")
        func validWrite() {
            let userBytes = makeUserBytes(functionCode: 6, sessionID: 0x20)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .write, sessionID: 0x20))
        }

        @Test("Valid writeContinue request")
        func validWriteContinue() {
            let userBytes = makeUserBytes(functionCode: 7, sessionID: 0x30)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .writeContinue, sessionID: 0x30))
        }

        @Test("Valid attention request")
        func validAttention() {
            let userBytes = makeUserBytes(functionCode: 8, sessionID: 0x40, sequence: 0x8000)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .valid(function: .attention, sessionID: 0x40))
        }

        @Test("Invalid function code zero")
        func invalidFunctionCodeZero() {
            let userBytes = makeUserBytes(functionCode: 0)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .invalidFunction(0))
        }

        @Test("Invalid function code too high")
        func invalidFunctionCodeTooHigh() {
            let userBytes = makeUserBytes(functionCode: 9)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .invalidFunction(9))
        }

        @Test("Invalid function code 0xFF")
        func invalidFunctionCode0xFF() {
            let userBytes = makeUserBytes(functionCode: 0xFF)
            let result = ASPRequestValidator.validate(userBytes: userBytes)

            #expect(result == .invalidFunction(0xFF))
        }

        @Test("Session ID matches expected")
        func sessionIDMatches() {
            let userBytes = makeUserBytes(functionCode: 2, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x42)

            #expect(result == .valid(function: .command, sessionID: 0x42))
        }

        @Test("Session ID mismatch")
        func sessionIDMismatch() {
            let userBytes = makeUserBytes(functionCode: 2, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x99)

            #expect(result == .sessionMismatch(expected: 0x99, actual: 0x42))
        }

        @Test("getStatus does not require session ID match")
        func getStatusSessionIndependent() {
            let userBytes = makeUserBytes(functionCode: 3, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x99)

            // Should still be valid even with mismatched session ID
            #expect(result == .valid(function: .getStatus, sessionID: 0x42))
        }

        @Test("openSession does not require session ID match")
        func openSessionSessionIndependent() {
            let userBytes = makeUserBytes(functionCode: 4, sessionID: 0xAB)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x00)

            // Should still be valid even with mismatched session ID
            #expect(result == .valid(function: .openSession, sessionID: 0xAB))
        }

        @Test("closeSession requires session ID match")
        func closeSessionRequiresSessionID() {
            let userBytes = makeUserBytes(functionCode: 1, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x99)

            #expect(result == .sessionMismatch(expected: 0x99, actual: 0x42))
        }

        @Test("tickle requires session ID match")
        func tickleRequiresSessionID() {
            let userBytes = makeUserBytes(functionCode: 5, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x99)

            #expect(result == .sessionMismatch(expected: 0x99, actual: 0x42))
        }

        @Test("write requires session ID match")
        func writeRequiresSessionID() {
            let userBytes = makeUserBytes(functionCode: 6, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x99)

            #expect(result == .sessionMismatch(expected: 0x99, actual: 0x42))
        }

        @Test("attention requires session ID match")
        func attentionRequiresSessionID() {
            let userBytes = makeUserBytes(functionCode: 8, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x99)

            #expect(result == .sessionMismatch(expected: 0x99, actual: 0x42))
        }

        @Test("No session validation when expectedSessionID is nil")
        func noSessionValidationWhenNil() {
            let userBytes = makeUserBytes(functionCode: 2, sessionID: 0x42)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: nil)

            // Should be valid without session check
            #expect(result == .valid(function: .command, sessionID: 0x42))
        }

        @Test("Session ID 0x00 matches expected 0x00")
        func sessionIDZeroMatches() {
            let userBytes = makeUserBytes(functionCode: 2, sessionID: 0x00)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0x00)

            #expect(result == .valid(function: .command, sessionID: 0x00))
        }

        @Test("Session ID 0xFF matches expected 0xFF")
        func sessionID0xFFMatches() {
            let userBytes = makeUserBytes(functionCode: 2, sessionID: 0xFF)
            let result = ASPRequestValidator.validate(userBytes: userBytes, expectedSessionID: 0xFF)

            #expect(result == .valid(function: .command, sessionID: 0xFF))
        }
    }

    // MARK: - validateControlByte() Tests

    @Suite("Control Byte Validation")
    struct ControlByteValidationTests {

        @Test("Request control byte is valid")
        func requestControlValid() {
            // 0x40 = TReq
            #expect(ASPRequestValidator.validateControlByte(0x40) == true)
        }

        @Test("Request control byte with XO is valid")
        func requestControlWithXOValid() {
            // 0x60 = TReq + XO
            #expect(ASPRequestValidator.validateControlByte(0x60) == true)
        }

        @Test("Response control byte is valid")
        func responseControlValid() {
            // 0x80 = TResp
            #expect(ASPRequestValidator.validateControlByte(0x80) == true)
        }

        @Test("Response control byte with EOM is valid")
        func responseControlWithEOMValid() {
            // 0x90 = TResp + EOM
            #expect(ASPRequestValidator.validateControlByte(0x90) == true)
        }

        @Test("Release control byte is valid")
        func releaseControlValid() {
            // 0xC0 = TRel
            #expect(ASPRequestValidator.validateControlByte(0xC0) == true)
        }

        @Test("Unknown control byte 0x00 is invalid")
        func unknownControl0x00Invalid() {
            #expect(ASPRequestValidator.validateControlByte(0x00) == false)
        }

        @Test("Unknown control byte 0x20 is invalid")
        func unknownControl0x20Invalid() {
            // 0x20 alone is not a valid function type
            #expect(ASPRequestValidator.validateControlByte(0x20) == false)
        }

        @Test("Unknown control byte 0x10 is invalid")
        func unknownControl0x10Invalid() {
            #expect(ASPRequestValidator.validateControlByte(0x10) == false)
        }

        @Test("Unknown control byte 0x30 is invalid")
        func unknownControl0x30Invalid() {
            #expect(ASPRequestValidator.validateControlByte(0x30) == false)
        }

        @Test("Control byte with extra bits set still valid")
        func controlByteWithExtraBits() {
            // 0x7F = 0x40 (TReq) | 0x3F (extra bits)
            #expect(ASPRequestValidator.validateControlByte(0x7F) == true)
        }

        @Test("All request variants are valid")
        func allRequestVariantsValid() {
            // TReq base is 0x40, bits 0-5 can vary
            for lowBits: UInt8 in 0..<0x40 {
                let control = 0x40 | lowBits
                #expect(ASPRequestValidator.validateControlByte(control) == true)
            }
        }

        @Test("All response variants are valid")
        func allResponseVariantsValid() {
            // TResp base is 0x80, bits 0-5 can vary
            for lowBits: UInt8 in 0..<0x40 {
                let control = 0x80 | lowBits
                #expect(ASPRequestValidator.validateControlByte(control) == true)
            }
        }

        @Test("All release variants are valid")
        func allReleaseVariantsValid() {
            // TRel base is 0xC0, bits 0-5 can vary
            for lowBits: UInt8 in 0..<0x40 {
                let control = 0xC0 | lowBits
                #expect(ASPRequestValidator.validateControlByte(control) == true)
            }
        }
    }

    // MARK: - classifyRequest() Tests

    @Suite("Request Classification")
    struct RequestClassificationTests {

        private func makeUserBytes(functionCode: UInt8) -> UInt32 {
            return UInt32(functionCode) << 24
        }

        @Test("Classify closeSession")
        func classifyCloseSession() {
            let userBytes = makeUserBytes(functionCode: 1)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .closeSession)
        }

        @Test("Classify command")
        func classifyCommand() {
            let userBytes = makeUserBytes(functionCode: 2)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .command)
        }

        @Test("Classify getStatus")
        func classifyGetStatus() {
            let userBytes = makeUserBytes(functionCode: 3)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .getStatus)
        }

        @Test("Classify openSession")
        func classifyOpenSession() {
            let userBytes = makeUserBytes(functionCode: 4)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .openSession)
        }

        @Test("Classify tickle")
        func classifyTickle() {
            let userBytes = makeUserBytes(functionCode: 5)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .tickle)
        }

        @Test("Classify write")
        func classifyWrite() {
            let userBytes = makeUserBytes(functionCode: 6)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .write)
        }

        @Test("Classify writeContinue")
        func classifyWriteContinue() {
            let userBytes = makeUserBytes(functionCode: 7)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .writeContinue)
        }

        @Test("Classify attention")
        func classifyAttention() {
            let userBytes = makeUserBytes(functionCode: 8)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .attention)
        }

        @Test("Classify unknown function code 0")
        func classifyUnknownZero() {
            let userBytes = makeUserBytes(functionCode: 0)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .unknown)
        }

        @Test("Classify unknown function code 9")
        func classifyUnknownNine() {
            let userBytes = makeUserBytes(functionCode: 9)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .unknown)
        }

        @Test("Classify unknown function code 0xFF")
        func classifyUnknown0xFF() {
            let userBytes = makeUserBytes(functionCode: 0xFF)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .unknown)
        }

        @Test("Classify unknown function code 100")
        func classifyUnknown100() {
            let userBytes = makeUserBytes(functionCode: 100)
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .unknown)
        }

        @Test("Classification ignores session ID and sequence")
        func classificationIgnoresOtherFields() {
            // Set session ID and sequence to non-zero values
            let userBytes: UInt32 = (UInt32(2) << 24) | (UInt32(0xFF) << 16) | 0xFFFF
            #expect(ASPRequestValidator.classifyRequest(userBytes) == .command)
        }
    }

    // MARK: - isValidTickle() Tests

    @Suite("Tickle Validation")
    struct TickleValidationTests {

        private func makeTickleUserBytes(sessionID: UInt8) -> UInt32 {
            // Function code 5 = tickle
            return (UInt32(5) << 24) | (UInt32(sessionID) << 16)
        }

        @Test("Valid tickle with matching session ID")
        func validTickleMatchingSession() {
            let userBytes = makeTickleUserBytes(sessionID: 0x42)
            #expect(ASPRequestValidator.isValidTickle(userBytes: userBytes, expectedSessionID: 0x42) == true)
        }

        @Test("Invalid tickle with mismatched session ID")
        func invalidTickleMismatchedSession() {
            let userBytes = makeTickleUserBytes(sessionID: 0x42)
            #expect(ASPRequestValidator.isValidTickle(userBytes: userBytes, expectedSessionID: 0x99) == false)
        }

        @Test("Non-tickle function code is invalid")
        func nonTickleFunctionInvalid() {
            // Function code 2 = command
            let userBytes: UInt32 = (UInt32(2) << 24) | (UInt32(0x42) << 16)
            #expect(ASPRequestValidator.isValidTickle(userBytes: userBytes, expectedSessionID: 0x42) == false)
        }

        @Test("Tickle with session ID 0x00")
        func tickleWithSessionIDZero() {
            let userBytes = makeTickleUserBytes(sessionID: 0x00)
            #expect(ASPRequestValidator.isValidTickle(userBytes: userBytes, expectedSessionID: 0x00) == true)
        }

        @Test("Tickle with session ID 0xFF")
        func tickleWithSessionID0xFF() {
            let userBytes = makeTickleUserBytes(sessionID: 0xFF)
            #expect(ASPRequestValidator.isValidTickle(userBytes: userBytes, expectedSessionID: 0xFF) == true)
        }

        @Test("All other function codes are not tickles")
        func allOtherFunctionCodesNotTickles() {
            for funcCode: UInt8 in 0...8 where funcCode != 5 {
                let userBytes: UInt32 = (UInt32(funcCode) << 24) | (UInt32(0x42) << 16)
                #expect(ASPRequestValidator.isValidTickle(userBytes: userBytes, expectedSessionID: 0x42) == false)
            }
        }
    }

    // MARK: - parseAttention() Tests

    @Suite("Attention Parsing")
    struct AttentionParsingTests {

        private func makeAttentionUserBytes(sessionID: UInt8, code: UInt16) -> UInt32 {
            // Function code 8 = attention
            return (UInt32(8) << 24) | (UInt32(sessionID) << 16) | UInt32(code)
        }

        @Test("Parse valid attention")
        func parseValidAttention() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x42, code: 0x1234)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.sessionID == 0x42)
            #expect(attention?.code == 0x1234)
        }

        @Test("Parse attention returns nil for non-attention")
        func parseNonAttentionReturnsNil() {
            // Function code 2 = command
            let userBytes: UInt32 = (UInt32(2) << 24) | (UInt32(0x42) << 16) | 0x1234
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention == nil)
        }

        @Test("Parse attention with shutdown flag")
        func parseAttentionWithShutdown() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x11, code: 0x8000)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.isShutdown == true)
            #expect(attention?.isDisconnect == false)
        }

        @Test("Parse attention with disconnect flag")
        func parseAttentionWithDisconnect() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x22, code: 0x1000)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.isShutdown == false)
            #expect(attention?.isDisconnect == true)
        }

        @Test("Parse attention with both shutdown and disconnect")
        func parseAttentionWithBothFlags() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x33, code: 0x9000)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.isShutdown == true)
            #expect(attention?.isDisconnect == true)
        }

        @Test("Parse attention with neither shutdown nor disconnect")
        func parseAttentionWithNoFlags() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x44, code: 0x0001)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.isShutdown == false)
            #expect(attention?.isDisconnect == false)
        }

        @Test("Parse attention with code 0x0000")
        func parseAttentionCodeZero() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x55, code: 0x0000)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.code == 0x0000)
            #expect(attention?.isShutdown == false)
            #expect(attention?.isDisconnect == false)
        }

        @Test("Parse attention with code 0xFFFF")
        func parseAttentionCodeMax() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x66, code: 0xFFFF)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.code == 0xFFFF)
            #expect(attention?.isShutdown == true)
            #expect(attention?.isDisconnect == true)
        }

        @Test("Parse attention with session ID 0x00")
        func parseAttentionSessionIDZero() {
            let userBytes = makeAttentionUserBytes(sessionID: 0x00, code: 0x1234)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.sessionID == 0x00)
        }

        @Test("Parse attention with session ID 0xFF")
        func parseAttentionSessionID0xFF() {
            let userBytes = makeAttentionUserBytes(sessionID: 0xFF, code: 0x1234)
            let attention = ASPRequestValidator.parseAttention(userBytes)

            #expect(attention != nil)
            #expect(attention?.sessionID == 0xFF)
        }

        @Test("Parse returns nil for all non-attention function codes")
        func parseReturnsNilForNonAttention() {
            for funcCode: UInt8 in 0...9 where funcCode != 8 {
                let userBytes: UInt32 = (UInt32(funcCode) << 24) | (UInt32(0x42) << 16) | 0x8000
                let attention = ASPRequestValidator.parseAttention(userBytes)
                #expect(attention == nil)
            }
        }
    }

    // MARK: - AttentionData Tests

    @Suite("Attention Data")
    struct AttentionDataTests {

        @Test("AttentionData init")
        func attentionDataInit() {
            let data = ASPRequestValidator.AttentionData(sessionID: 0x42, code: 0x1234)

            #expect(data.sessionID == 0x42)
            #expect(data.code == 0x1234)
        }

        @Test("AttentionData isShutdown when bit 15 set")
        func attentionDataIsShutdown() {
            let data = ASPRequestValidator.AttentionData(sessionID: 0, code: 0x8000)
            #expect(data.isShutdown == true)
        }

        @Test("AttentionData not isShutdown when bit 15 clear")
        func attentionDataNotShutdown() {
            let data = ASPRequestValidator.AttentionData(sessionID: 0, code: 0x7FFF)
            #expect(data.isShutdown == false)
        }

        @Test("AttentionData isDisconnect when bit 12 set")
        func attentionDataIsDisconnect() {
            let data = ASPRequestValidator.AttentionData(sessionID: 0, code: 0x1000)
            #expect(data.isDisconnect == true)
        }

        @Test("AttentionData not isDisconnect when bit 12 clear")
        func attentionDataNotDisconnect() {
            let data = ASPRequestValidator.AttentionData(sessionID: 0, code: 0xEFFF)
            #expect(data.isDisconnect == false)
        }

        @Test("AttentionData Equatable")
        func attentionDataEquatable() {
            let data1 = ASPRequestValidator.AttentionData(sessionID: 0x42, code: 0x1234)
            let data2 = ASPRequestValidator.AttentionData(sessionID: 0x42, code: 0x1234)
            let data3 = ASPRequestValidator.AttentionData(sessionID: 0x42, code: 0x5678)

            #expect(data1 == data2)
            #expect(data1 != data3)
        }
    }

    // MARK: - ValidationResult Equatable Tests

    @Suite("Validation Result Equatable")
    struct ValidationResultEquatableTests {

        @Test("Valid results are equal")
        func validResultsEqual() {
            let result1 = ASPRequestValidator.ValidationResult.valid(function: .command, sessionID: 0x42)
            let result2 = ASPRequestValidator.ValidationResult.valid(function: .command, sessionID: 0x42)

            #expect(result1 == result2)
        }

        @Test("Valid results with different functions not equal")
        func validResultsDifferentFunctions() {
            let result1 = ASPRequestValidator.ValidationResult.valid(function: .command, sessionID: 0x42)
            let result2 = ASPRequestValidator.ValidationResult.valid(function: .tickle, sessionID: 0x42)

            #expect(result1 != result2)
        }

        @Test("Valid results with different session IDs not equal")
        func validResultsDifferentSessions() {
            let result1 = ASPRequestValidator.ValidationResult.valid(function: .command, sessionID: 0x42)
            let result2 = ASPRequestValidator.ValidationResult.valid(function: .command, sessionID: 0x99)

            #expect(result1 != result2)
        }

        @Test("InvalidFunction results are equal")
        func invalidFunctionResultsEqual() {
            let result1 = ASPRequestValidator.ValidationResult.invalidFunction(0x99)
            let result2 = ASPRequestValidator.ValidationResult.invalidFunction(0x99)

            #expect(result1 == result2)
        }

        @Test("InvalidFunction results with different codes not equal")
        func invalidFunctionResultsDifferent() {
            let result1 = ASPRequestValidator.ValidationResult.invalidFunction(0x99)
            let result2 = ASPRequestValidator.ValidationResult.invalidFunction(0xAA)

            #expect(result1 != result2)
        }

        @Test("SessionMismatch results are equal")
        func sessionMismatchResultsEqual() {
            let result1 = ASPRequestValidator.ValidationResult.sessionMismatch(expected: 0x42, actual: 0x99)
            let result2 = ASPRequestValidator.ValidationResult.sessionMismatch(expected: 0x42, actual: 0x99)

            #expect(result1 == result2)
        }

        @Test("SessionMismatch results with different expected not equal")
        func sessionMismatchDifferentExpected() {
            let result1 = ASPRequestValidator.ValidationResult.sessionMismatch(expected: 0x42, actual: 0x99)
            let result2 = ASPRequestValidator.ValidationResult.sessionMismatch(expected: 0x11, actual: 0x99)

            #expect(result1 != result2)
        }

        @Test("Different result types not equal")
        func differentResultTypesNotEqual() {
            let valid = ASPRequestValidator.ValidationResult.valid(function: .command, sessionID: 0x42)
            let invalid = ASPRequestValidator.ValidationResult.invalidFunction(2)
            let mismatch = ASPRequestValidator.ValidationResult.sessionMismatch(expected: 0x42, actual: 0x99)

            #expect(valid != invalid)
            #expect(valid != mismatch)
            #expect(invalid != mismatch)
        }
    }

    // MARK: - Edge Cases and Boundary Tests

    @Suite("Edge Cases")
    struct EdgeCaseTests {

        @Test("User bytes 0x00000000")
        func userBytesAllZeros() {
            let result = ASPRequestValidator.validate(userBytes: 0x00000000)
            #expect(result == .invalidFunction(0))
        }

        @Test("User bytes 0xFFFFFFFF")
        func userBytesAllOnes() {
            let result = ASPRequestValidator.validate(userBytes: 0xFFFFFFFF)
            #expect(result == .invalidFunction(0xFF))
        }

        @Test("Max valid function code 8")
        func maxValidFunctionCode() {
            let userBytes: UInt32 = UInt32(8) << 24
            let result = ASPRequestValidator.validate(userBytes: userBytes)
            #expect(result == .valid(function: .attention, sessionID: 0))
        }

        @Test("Min valid function code 1")
        func minValidFunctionCode() {
            let userBytes: UInt32 = UInt32(1) << 24
            let result = ASPRequestValidator.validate(userBytes: userBytes)
            #expect(result == .valid(function: .closeSession, sessionID: 0))
        }

        @Test("Classification is consistent with validation")
        func classificationConsistentWithValidation() {
            for funcCode: UInt8 in 1...8 {
                let userBytes: UInt32 = UInt32(funcCode) << 24
                let validationResult = ASPRequestValidator.validate(userBytes: userBytes)
                let classificationResult = ASPRequestValidator.classifyRequest(userBytes)

                // Both should recognize the function
                if case .valid(let function, _) = validationResult {
                    switch classificationResult {
                    case .closeSession: #expect(function == .closeSession)
                    case .command: #expect(function == .command)
                    case .getStatus: #expect(function == .getStatus)
                    case .openSession: #expect(function == .openSession)
                    case .tickle: #expect(function == .tickle)
                    case .write: #expect(function == .write)
                    case .writeContinue: #expect(function == .writeContinue)
                    case .attention: #expect(function == .attention)
                    case .unknown: Issue.record("Should not be unknown for valid function")
                    }
                }
            }
        }

        @Test("Invalid function codes return unknown from classifyRequest")
        func invalidFunctionCodesReturnUnknown() {
            for funcCode: UInt8 in [0, 9, 10, 50, 100, 200, 255] {
                let userBytes: UInt32 = UInt32(funcCode) << 24
                #expect(ASPRequestValidator.classifyRequest(userBytes) == .unknown)
            }
        }
    }
}
