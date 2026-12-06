// AFPToSMBErrorMapperTests.swift
// Tests
//
// Unit tests for AFPToSMBErrorMapper - maps AFP errors to SMB NTStatus codes

import Foundation
import Testing
@testable import AFPProtocol
@testable import SMBServer

@Suite(.serialized) struct AFPToSMBErrorMapperTests {

    @Test func mapsAccessDeniedError() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.accessDenied.rawValue)) == .accessDenied)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.userNotAuth.rawValue)) == .accessDenied)
    }

    @Test func mapsNotFoundErrors() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.objectNotFound.rawValue)) == .objectNameNotFound)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.itemNotFound.rawValue)) == .objectNameNotFound)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.dirNotFound.rawValue)) == .objectPathNotFound)
    }

    @Test func mapsParamErrAsInvalidParameter() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.paramErr.rawValue)) == .invalidParameter)
    }

    @Test func mapsObjectExistsError() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.objectExists.rawValue)) == .objectNameCollision)
    }

    @Test func mapsWriteProtectionAndDiskFull() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.volLocked.rawValue)) == .mediaWriteProtected)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.objectLocked.rawValue)) == .mediaWriteProtected)
        #expect(AFPToSMBErrorMapper.map(.readOnlyMode) == .mediaWriteProtected)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.diskFull.rawValue)) == .diskFull)
    }

    @Test func mapsSharingAndLockErrors() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.fileBusy.rawValue)) == .sharingViolation)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.denyConflict.rawValue)) == .sharingViolation)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.lockErr.rawValue)) == .fileLockConflict)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.dirNotEmpty.rawValue)) == .directoryNotEmpty)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.cantMove.rawValue)) == .cannotDelete)
    }

    @Test func mapsNonAFPErrors() {
        struct TestError: Error {}
        #expect(AFPToSMBErrorMapper.map(.notConnected) == .connectionDisconnected)
        #expect(AFPToSMBErrorMapper.map(.connectionFailed(underlying: TestError())) == .connectionDisconnected)
        #expect(AFPToSMBErrorMapper.map(.protocolError("bad")) == .invalidNetworkResponse)
        #expect(AFPToSMBErrorMapper.map(.unsupportedVersion("AFP3.0")) == .notSupported)
        #expect(AFPToSMBErrorMapper.map(.unsupportedUAM("Kerberos")) == .notSupported)
        #expect(AFPToSMBErrorMapper.map(.authenticationFailed("bad")) == .logonFailure)
    }

    @Test func mapsSuccessAndUnknownCodes() {
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.noError.rawValue)) == .success)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: -9999)) == .unsuccessful)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: 12345)) == .unsuccessful)
    }

    @Test func preservesMappingWithPayload() {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.accessDenied.rawValue, payload: payload)) == .accessDenied)
        #expect(AFPToSMBErrorMapper.map(.afpError(code: AFPResultCode.objectNotFound.rawValue, payload: payload)) == .objectNameNotFound)
    }

    @Test func allErrorMappingsProduceErrorStatuses() {
        let testCases: [AFPError] = [
            .afpError(code: AFPResultCode.accessDenied.rawValue),
            .afpError(code: AFPResultCode.objectNotFound.rawValue),
            .afpError(code: AFPResultCode.objectExists.rawValue),
            .afpError(code: AFPResultCode.volLocked.rawValue),
            .afpError(code: AFPResultCode.dirNotEmpty.rawValue),
            .afpError(code: AFPResultCode.diskFull.rawValue),
            .notConnected,
            .readOnlyMode,
        ]
        for error in testCases {
            let status = AFPToSMBErrorMapper.map(error)
            #expect(status.isError, "Expected \(status) to be an error status")
        }
    }
}
