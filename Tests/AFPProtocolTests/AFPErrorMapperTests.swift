// AFPErrorMapperTests.swift
// AfterTalk Tests
//
// Tests for AFP error mapping

import Testing
import Foundation
@testable import AFPProtocol

@Suite("AFP Error Mapper Tests")
struct AFPErrorMapperTests {

    // MARK: - Description Tests

    @Test("Describe no error")
    func describeNoError() {
        let description = AFPErrorMapper.describe(code: 0)
        #expect(description == "No error")
    }

    @Test("Describe access denied")
    func describeAccessDenied() {
        let description = AFPErrorMapper.describe(code: -5000)
        #expect(description.lowercased().contains("access") || description.lowercased().contains("denied"))
    }

    @Test("Describe authentication failed")
    func describeAuthFailed() {
        let description = AFPErrorMapper.describe(code: -5001)
        #expect(description.lowercased().contains("auth"))
    }

    @Test("Describe object not found")
    func describeObjectNotFound() {
        let description = AFPErrorMapper.describe(code: -5018)
        #expect(description.lowercased().contains("not found"))
    }

    @Test("Describe unknown error")
    func describeUnknownError() {
        let description = AFPErrorMapper.describe(code: -9999)
        #expect(description.contains("-9999"))
    }

    @Test("Describe common errors")
    func describeCommonErrors() {
        let errorCodes: [Int32] = [
            -5000, -5001, -5006, -5007, -5010, -5012,
            -5017, -5018, -5022, -5023, -5024, -5027, -5030
        ]

        for code in errorCodes {
            let description = AFPErrorMapper.describe(code: code)
            #expect(!description.isEmpty, "Code \(code) should have a description")
            #expect(!description.contains("Unknown"), "Code \(code) should have a known description")
        }
    }

    // MARK: - POSIX Errno Tests

    @Test("Map no error to 0")
    func mapNoErrorToZero() {
        let errno = AFPErrorMapper.toPOSIXErrno(0)
        #expect(errno == 0)
    }

    @Test("Map access denied to EACCES")
    func mapAccessDeniedToEACCES() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5000)
        #expect(errno == EACCES)
    }

    @Test("Map deny conflict to EAGAIN")
    func mapDenyConflictToEAGAIN() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5006)
        #expect(errno == EAGAIN)
    }

    @Test("Map directory not empty to ENOTEMPTY")
    func mapDirNotEmptyToENOTEMPTY() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5007)
        #expect(errno == ENOTEMPTY)
    }

    @Test("Map disk full to ENOSPC")
    func mapDiskFullToENOSPC() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5008)
        #expect(errno == ENOSPC)
    }

    @Test("Map file busy to EBUSY")
    func mapFileBusyToEBUSY() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5010)
        #expect(errno == EBUSY)
    }

    @Test("Map object not found to ENOENT")
    func mapObjectNotFoundToENOENT() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5018)
        #expect(errno == ENOENT)
    }

    @Test("Map object exists to EEXIST")
    func mapObjectExistsToEEXIST() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5017)
        #expect(errno == EEXIST)
    }

    @Test("Map parameter error to EINVAL")
    func mapParamErrorToEINVAL() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5019)
        #expect(errno == EINVAL)
    }

    @Test("Map session closed to ENOTCONN")
    func mapSessionClosedToENOTCONN() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5022)
        #expect(errno == ENOTCONN)
    }

    @Test("Map call not supported to ENOTSUP")
    func mapCallNotSupportedToENOTSUP() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5024)
        #expect(errno == ENOTSUP)
    }

    @Test("Map too many files to EMFILE")
    func mapTooManyFilesToEMFILE() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5026)
        #expect(errno == EMFILE)
    }

    @Test("Map volume locked to EROFS")
    func mapVolumeLockedToEROFS() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5031)
        #expect(errno == EROFS)
    }

    @Test("Map different volume to EXDEV")
    func mapDiffVolumeToEXDEV() {
        let errno = AFPErrorMapper.toPOSIXErrno(-5036)
        #expect(errno == EXDEV)
    }

    @Test("Map unknown error to EIO")
    func mapUnknownErrorToEIO() {
        let errno = AFPErrorMapper.toPOSIXErrno(-9999)
        #expect(errno == EIO)
    }

    // MARK: - Classification Tests

    @Test("Authentication required check")
    func isAuthenticationRequired() {
        #expect(AFPErrorMapper.isAuthenticationRequired(-5001))
        #expect(AFPErrorMapper.isAuthenticationRequired(-5023))
        #expect(!AFPErrorMapper.isAuthenticationRequired(-5000))
        #expect(!AFPErrorMapper.isAuthenticationRequired(0))
    }

    @Test("Retryable error check")
    func isRetryable() {
        #expect(AFPErrorMapper.isRetryable(-5006))   // Deny conflict
        #expect(AFPErrorMapper.isRetryable(-5010))   // File busy
        #expect(AFPErrorMapper.isRetryable(-5014))   // Misc error
        #expect(!AFPErrorMapper.isRetryable(-5000))  // Access denied
        #expect(!AFPErrorMapper.isRetryable(-5047))  // Already logged in
        #expect(!AFPErrorMapper.isRetryable(0))
    }

    @Test("Session error check")
    func isSessionError() {
        #expect(AFPErrorMapper.isSessionError(-5016))  // No server
        #expect(AFPErrorMapper.isSessionError(-5022))  // Session closed
        #expect(AFPErrorMapper.isSessionError(-5027))  // Server going down
        #expect(!AFPErrorMapper.isSessionError(-5000))
        #expect(!AFPErrorMapper.isSessionError(0))
    }

    // MARK: - Result Code Enum Tests

    @Test("Result code enum values")
    func resultCodeEnumValues() {
        #expect(AFPResultCode.noError.rawValue == 0)
        #expect(AFPResultCode.accessDenied.rawValue == -5000)
        #expect(AFPResultCode.objectNotFound.rawValue == -5018)
        #expect(AFPResultCode.userNotAuth.rawValue == -5023)
    }

    @Test("Result code enum pattern matching")
    func resultCodePatternMatching() {
        let code: Int32 = -5018

        switch AFPResultCode(rawValue: code) {
        case .objectNotFound:
            // Expected
            break
        default:
            Issue.record("Should match objectNotFound")
        }
    }
}

#if !os(WASI)
@Suite("DSI receive backlog")
struct FrameBacklogTests {
    @Test("Reading pauses at the frame or byte limit and goes on once most is taken")
    func limits() {
        let frames = FrameBacklog()
        for _ in 1..<FrameBacklog.maxFrames { #expect(!frames.add(bytes: 16)) }
        #expect(frames.add(bytes: 16))
        #expect(!frames.add(bytes: 16), "reading is paused only once")
        for _ in 0..<(FrameBacklog.maxFrames - FrameBacklog.resumeFrames) { #expect(!frames.remove(bytes: 16)) }
        #expect(frames.remove(bytes: 16))

        let bytes = FrameBacklog()
        #expect(bytes.add(bytes: FrameBacklog.maxBytes))
        #expect(bytes.remove(bytes: FrameBacklog.maxBytes))
    }
}
#endif
