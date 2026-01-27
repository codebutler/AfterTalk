// AFPToSMBErrorMapperTests.swift
// Tests
//
// Unit tests for AFPToSMBErrorMapper - maps AFP errors to SMB NTStatus codes

import Foundation
import Testing
@testable import AFPProtocol
@testable import SMBServer

@Suite(.serialized) struct AFPToSMBErrorMapperTests {

    // MARK: - AFP Error Code Mapping Tests

    @Test func mapsAccessDeniedError() {
        let error = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsObjectNotFoundError() {
        let error = AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .objectNameNotFound)
    }

    @Test func mapsParamErrAsNotFound() {
        // ParamErr (-5019) is often used to indicate not found
        let error = AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .objectNameNotFound)
    }

    @Test func mapsObjectExistsError() {
        let error = AFPError.afpError(code: AFPResultCode.objectExists.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .objectNameCollision)
    }

    @Test func mapsVolLockedError() {
        let error = AFPError.afpError(code: AFPResultCode.volLocked.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsDirNotEmptyError() {
        let error = AFPError.afpError(code: AFPResultCode.dirNotEmpty.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .directoryNotEmpty)
    }

    // MARK: - Unmapped AFP Error Codes

    @Test func mapsUnknownAFPErrorToAccessDenied() {
        // Use an AFP error code that isn't explicitly mapped
        let error = AFPError.afpError(code: AFPResultCode.diskFull.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsFileBusyToAccessDenied() {
        let error = AFPError.afpError(code: AFPResultCode.fileBusy.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsDenyConflictToAccessDenied() {
        let error = AFPError.afpError(code: AFPResultCode.denyConflict.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsUserNotAuthToAccessDenied() {
        let error = AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsObjectLockedToAccessDenied() {
        let error = AFPError.afpError(code: AFPResultCode.objectLocked.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    // MARK: - Non-AFP Error Cases

    @Test func mapsNotConnectedError() {
        let error = AFPError.notConnected
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsReadOnlyModeError() {
        let error = AFPError.readOnlyMode
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsConnectionFailedError() {
        struct TestError: Error {}
        let error = AFPError.connectionFailed(underlying: TestError())
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsProtocolError() {
        let error = AFPError.protocolError("Test protocol error")
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsUnsupportedVersionError() {
        let error = AFPError.unsupportedVersion("AFP3.0")
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsUnsupportedUAMError() {
        let error = AFPError.unsupportedUAM("Kerberos")
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsAuthenticationFailedError() {
        let error = AFPError.authenticationFailed("Invalid password")
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    // MARK: - AFP Error with Payload

    @Test func mapsAFPErrorWithPayload() {
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let error = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue, payload: payload)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsObjectNotFoundWithPayload() {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let error = AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue, payload: payload)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .objectNameNotFound)
    }

    // MARK: - Verify Correct AFP Result Codes

    @Test func verifyAFPResultCodeValues() {
        // Ensure the AFP result codes have the expected values
        #expect(AFPResultCode.accessDenied.rawValue == -5000)
        #expect(AFPResultCode.dirNotEmpty.rawValue == -5007)
        #expect(AFPResultCode.objectExists.rawValue == -5017)
        #expect(AFPResultCode.objectNotFound.rawValue == -5018)
        #expect(AFPResultCode.paramErr.rawValue == -5019)
        #expect(AFPResultCode.volLocked.rawValue == -5031)
    }

    // MARK: - Additional AFP Error Codes (Fallback to Default)

    @Test func mapsItemNotFoundToDefault() {
        // itemNotFound (-5012) is not explicitly mapped, falls to default
        let error = AFPError.afpError(code: AFPResultCode.itemNotFound.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsDirNotFoundToDefault() {
        // dirNotFound (-5029) is not explicitly mapped, falls to default
        let error = AFPError.afpError(code: AFPResultCode.dirNotFound.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsCantMoveToDefault() {
        let error = AFPError.afpError(code: AFPResultCode.cantMove.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsLockErrToDefault() {
        let error = AFPError.afpError(code: AFPResultCode.lockErr.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsNoErrorToDefault() {
        // noError (0) should fall through to default
        let error = AFPError.afpError(code: AFPResultCode.noError.rawValue)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    // MARK: - Boundary/Edge Cases

    @Test func mapsArbitraryNegativeCode() {
        // An arbitrary negative code not defined in AFPResultCode
        let error = AFPError.afpError(code: -9999)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsArbitraryPositiveCode() {
        // An arbitrary positive code
        let error = AFPError.afpError(code: 12345)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    @Test func mapsZeroCode() {
        // Zero code
        let error = AFPError.afpError(code: 0)
        let status = AFPToSMBErrorMapper.map(error)
        #expect(status == .accessDenied)
    }

    // MARK: - NTStatus Verification

    @Test func verifyReturnedNTStatusValues() {
        // Verify that the returned NTStatus values are correct
        #expect(NTStatus.accessDenied.rawValue == 0xC0000022)
        #expect(NTStatus.objectNameNotFound.rawValue == 0xC0000034)
        #expect(NTStatus.objectNameCollision.rawValue == 0xC0000035)
        #expect(NTStatus.directoryNotEmpty.rawValue == 0xC0000101)
    }

    @Test func allReturnedStatusesAreErrors() {
        // All statuses returned by the mapper should be error statuses
        let testCases: [AFPError] = [
            .afpError(code: AFPResultCode.accessDenied.rawValue),
            .afpError(code: AFPResultCode.objectNotFound.rawValue),
            .afpError(code: AFPResultCode.objectExists.rawValue),
            .afpError(code: AFPResultCode.volLocked.rawValue),
            .afpError(code: AFPResultCode.dirNotEmpty.rawValue),
            .notConnected,
            .readOnlyMode,
        ]

        for error in testCases {
            let status = AFPToSMBErrorMapper.map(error)
            #expect(status.isError, "Expected \(status) to be an error status")
        }
    }
}
