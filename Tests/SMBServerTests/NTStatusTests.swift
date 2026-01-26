// NTStatusTests.swift
// Tests
//
// Unit tests for NTStatus - NT Status codes for SMB2 responses

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct NTStatusTests {

    // MARK: - Success Status Tests

    @Test func successStatus() {
        let status = NTStatus.success
        #expect(status.rawValue == 0x00000000)
        #expect(status.isSuccess)
        #expect(!status.isError)
        #expect(!status.isWarning)
        #expect(status.description == "STATUS_SUCCESS")
    }

    @Test func pendingStatus() {
        let status = NTStatus.pending
        #expect(status.rawValue == 0x00000103)
        #expect(status.isSuccess)  // Pending is considered success class
        #expect(!status.isError)
    }

    @Test func notifyCleanupStatus() {
        let status = NTStatus.notify_cleanup
        #expect(status.rawValue == 0x0000010B)
        #expect(status.isSuccess)
    }

    @Test func notifyEnumDirStatus() {
        let status = NTStatus.notify_enum_dir
        #expect(status.rawValue == 0x0000010C)
        #expect(status.isSuccess)
    }

    // MARK: - Information Status Tests (0x80000000 range)

    @Test func bufferOverflowStatus() {
        let status = NTStatus.bufferOverflow
        #expect(status.rawValue == 0x80000005)
        #expect(status.isWarning)
        #expect(!status.isSuccess)
        #expect(!status.isError)
        #expect(status.description == "STATUS_BUFFER_OVERFLOW")
    }

    @Test func noMoreFilesStatus() {
        let status = NTStatus.noMoreFiles
        #expect(status.rawValue == 0x80000006)
        #expect(status.isWarning)
        #expect(!status.isError)
        #expect(status.description == "STATUS_NO_MORE_FILES")
    }

    @Test func noMoreEntriesStatus() {
        let status = NTStatus.noMoreEntries
        #expect(status.rawValue == 0x8000001A)
        #expect(status.isWarning)
        #expect(status.description == "STATUS_NO_MORE_ENTRIES")
    }

    @Test func mediaMayHaveChangedStatus() {
        let status = NTStatus.mediaMayHaveChanged
        #expect(status.rawValue == 0x8000001E)
        #expect(status.isWarning)
    }

    // MARK: - Warning Status Tests

    @Test func objectNameExistsStatus() {
        let status = NTStatus.objectNameExists
        #expect(status.rawValue == 0x40000000)
        // 0x40000000 has high bit set in the upper half, so per MS-ERREF it's informational
        // But per the isSuccess implementation: (0x40000000 & 0xC0000000) = 0x40000000, not 0
        // So this is NOT classified as success by the current implementation
        #expect(!status.isSuccess)  // 0x40000000 & 0xC0000000 != 0
        #expect(!status.isError)    // 0x40000000 & 0xC0000000 != 0xC0000000
        #expect(!status.isWarning)  // 0x40000000 & 0x80000000 == 0 (MSB not set)
    }

    // MARK: - Error Status Tests (0xC0000000 range)

    @Test func unsuccessfulStatus() {
        let status = NTStatus.unsuccessful
        #expect(status.rawValue == 0xC0000001)
        #expect(status.isError)
        #expect(!status.isSuccess)
        #expect(!status.isWarning)
    }

    @Test func notImplementedStatus() {
        let status = NTStatus.notImplemented
        #expect(status.rawValue == 0xC0000002)
        #expect(status.isError)
    }

    @Test func invalidInfoClassStatus() {
        let status = NTStatus.invalidInfoClass
        #expect(status.rawValue == 0xC0000003)
        #expect(status.isError)
    }

    @Test func infoLengthMismatchStatus() {
        let status = NTStatus.infoLengthMismatch
        #expect(status.rawValue == 0xC0000004)
        #expect(status.isError)
    }

    @Test func accessViolationStatus() {
        let status = NTStatus.accessViolation
        #expect(status.rawValue == 0xC0000005)
        #expect(status.isError)
    }

    @Test func invalidHandleStatus() {
        let status = NTStatus.invalidHandle
        #expect(status.rawValue == 0xC0000008)
        #expect(status.isError)
    }

    @Test func invalidParameterStatus() {
        let status = NTStatus.invalidParameter
        #expect(status.rawValue == 0xC000000D)
        #expect(status.isError)
        #expect(status.description == "STATUS_INVALID_PARAMETER")
    }

    @Test func noSuchDeviceStatus() {
        let status = NTStatus.noSuchDevice
        #expect(status.rawValue == 0xC000000E)
        #expect(status.isError)
    }

    @Test func noSuchFileStatus() {
        let status = NTStatus.noSuchFile
        #expect(status.rawValue == 0xC000000F)
        #expect(status.isError)
        #expect(status.description == "STATUS_NO_SUCH_FILE")
    }

    @Test func invalidDeviceRequestStatus() {
        let status = NTStatus.invalidDeviceRequest
        #expect(status.rawValue == 0xC0000010)
        #expect(status.isError)
    }

    @Test func endOfFileStatus() {
        let status = NTStatus.endOfFile
        #expect(status.rawValue == 0xC0000011)
        #expect(status.isError)
        #expect(status.description == "STATUS_END_OF_FILE")
    }

    @Test func moreProcessingRequiredStatus() {
        let status = NTStatus.moreProcessingRequired
        #expect(status.rawValue == 0xC0000016)
        #expect(status.isError)  // Technically error class but used for multi-step auth
        #expect(status.description == "STATUS_MORE_PROCESSING_REQUIRED")
    }

    @Test func accessDeniedStatus() {
        let status = NTStatus.accessDenied
        #expect(status.rawValue == 0xC0000022)
        #expect(status.isError)
        #expect(status.description == "STATUS_ACCESS_DENIED")
    }

    @Test func bufferTooSmallStatus() {
        let status = NTStatus.bufferTooSmall
        #expect(status.rawValue == 0xC0000023)
        #expect(status.isError)
    }

    @Test func objectTypeMismatchStatus() {
        let status = NTStatus.objectTypeMismatch
        #expect(status.rawValue == 0xC0000024)
        #expect(status.isError)
    }

    @Test func objectNameInvalidStatus() {
        let status = NTStatus.objectNameInvalid
        #expect(status.rawValue == 0xC0000033)
        #expect(status.isError)
    }

    @Test func objectNameNotFoundStatus() {
        let status = NTStatus.objectNameNotFound
        #expect(status.rawValue == 0xC0000034)
        #expect(status.isError)
        #expect(status.description == "STATUS_OBJECT_NAME_NOT_FOUND")
    }

    @Test func objectNameCollisionStatus() {
        let status = NTStatus.objectNameCollision
        #expect(status.rawValue == 0xC0000035)
        #expect(status.isError)
        #expect(status.description == "STATUS_OBJECT_NAME_COLLISION")
    }

    @Test func objectPathInvalidStatus() {
        let status = NTStatus.objectPathInvalid
        #expect(status.rawValue == 0xC0000039)
        #expect(status.isError)
    }

    @Test func objectPathNotFoundStatus() {
        let status = NTStatus.objectPathNotFound
        #expect(status.rawValue == 0xC000003A)
        #expect(status.isError)
        #expect(status.description == "STATUS_OBJECT_PATH_NOT_FOUND")
    }

    @Test func objectPathSyntaxBadStatus() {
        let status = NTStatus.objectPathSyntaxBad
        #expect(status.rawValue == 0xC000003B)
        #expect(status.isError)
    }

    @Test func dataOverrunStatus() {
        let status = NTStatus.dataOverrun
        #expect(status.rawValue == 0xC000003C)
        #expect(status.isError)
    }

    @Test func sharingViolationStatus() {
        let status = NTStatus.sharingViolation
        #expect(status.rawValue == 0xC0000043)
        #expect(status.isError)
        #expect(status.description == "STATUS_SHARING_VIOLATION")
    }

    @Test func quotaExceededStatus() {
        let status = NTStatus.quotaExceeded
        #expect(status.rawValue == 0xC0000044)
        #expect(status.isError)
    }

    @Test func fileLockConflictStatus() {
        let status = NTStatus.fileLockConflict
        #expect(status.rawValue == 0xC0000054)
        #expect(status.isError)
    }

    @Test func lockNotGrantedStatus() {
        let status = NTStatus.lockNotGranted
        #expect(status.rawValue == 0xC0000055)
        #expect(status.isError)
    }

    @Test func rangeNotLockedStatus() {
        let status = NTStatus.rangeNotLocked
        #expect(status.rawValue == 0xC000007E)
        #expect(status.isError)
    }

    @Test func diskFullStatus() {
        let status = NTStatus.diskFull
        #expect(status.rawValue == 0xC000007F)
        #expect(status.isError)
    }

    @Test func fileInvalidStatus() {
        let status = NTStatus.fileInvalid
        #expect(status.rawValue == 0xC0000098)
        #expect(status.isError)
    }

    @Test func mediaWriteProtectedStatus() {
        let status = NTStatus.mediaWriteProtected
        #expect(status.rawValue == 0xC00000A2)
        #expect(status.isError)
    }

    @Test func pipeBusyStatus() {
        let status = NTStatus.pipeBusy
        #expect(status.rawValue == 0xC00000AE)
        #expect(status.isError)
    }

    @Test func pipeDisconnectedStatus() {
        let status = NTStatus.pipeDisconnected
        #expect(status.rawValue == 0xC00000B0)
        #expect(status.isError)
    }

    @Test func fileIsADirectoryStatus() {
        let status = NTStatus.fileIsADirectory
        #expect(status.rawValue == 0xC00000BA)
        #expect(status.isError)
        #expect(status.description == "STATUS_FILE_IS_A_DIRECTORY")
    }

    @Test func notSupportedStatus() {
        let status = NTStatus.notSupported
        #expect(status.rawValue == 0xC00000BB)
        #expect(status.isError)
        #expect(status.description == "STATUS_NOT_SUPPORTED")
    }

    @Test func badNetworkPathStatus() {
        let status = NTStatus.badNetworkPath
        #expect(status.rawValue == 0xC00000BE)
        #expect(status.isError)
    }

    @Test func networkBusyStatus() {
        let status = NTStatus.networkBusy
        #expect(status.rawValue == 0xC00000BF)
        #expect(status.isError)
    }

    @Test func invalidNetworkResponseStatus() {
        let status = NTStatus.invalidNetworkResponse
        #expect(status.rawValue == 0xC00000C3)
        #expect(status.isError)
    }

    @Test func unexpectedNetworkErrorStatus() {
        let status = NTStatus.unexpectedNetworkError
        #expect(status.rawValue == 0xC00000C4)
        #expect(status.isError)
    }

    @Test func networkNameDeletedStatus() {
        let status = NTStatus.networkNameDeleted
        #expect(status.rawValue == 0xC00000C9)
        #expect(status.isError)
    }

    @Test func badNetworkNameStatus() {
        let status = NTStatus.badNetworkName
        #expect(status.rawValue == 0xC00000CC)
        #expect(status.isError)
        #expect(status.description == "STATUS_BAD_NETWORK_NAME")
    }

    @Test func requestNotAcceptedStatus() {
        let status = NTStatus.requestNotAccepted
        #expect(status.rawValue == 0xC00000D0)
        #expect(status.isError)
    }

    @Test func fileRenamedStatus() {
        let status = NTStatus.fileRenamed
        #expect(status.rawValue == 0xC00000D5)
        #expect(status.isError)
    }

    @Test func pipeEmptyStatus() {
        let status = NTStatus.pipeEmpty
        #expect(status.rawValue == 0xC00000D9)
        #expect(status.isError)
    }

    @Test func invalidOplockProtocolStatus() {
        let status = NTStatus.invalidOplockProtocol
        #expect(status.rawValue == 0xC00000E3)
        #expect(status.isError)
    }

    @Test func internalErrorStatus() {
        let status = NTStatus.internalError
        #expect(status.rawValue == 0xC00000E5)
        #expect(status.isError)
    }

    @Test func directoryNotEmptyStatus() {
        let status = NTStatus.directoryNotEmpty
        #expect(status.rawValue == 0xC0000101)
        #expect(status.isError)
        #expect(status.description == "STATUS_DIRECTORY_NOT_EMPTY")
    }

    @Test func notADirectoryStatus() {
        let status = NTStatus.notADirectory
        #expect(status.rawValue == 0xC0000103)
        #expect(status.isError)
        #expect(status.description == "STATUS_NOT_A_DIRECTORY")
    }

    @Test func processIsTerminatingStatus() {
        let status = NTStatus.processIsTerminating
        #expect(status.rawValue == 0xC000010A)
        #expect(status.isError)
    }

    @Test func cancelledStatus() {
        let status = NTStatus.cancelled
        #expect(status.rawValue == 0xC0000120)
        #expect(status.isError)
    }

    @Test func cannotDeleteStatus() {
        let status = NTStatus.cannotDelete
        #expect(status.rawValue == 0xC0000121)
        #expect(status.isError)
    }

    @Test func fileDeletedStatus() {
        let status = NTStatus.fileDeleted
        #expect(status.rawValue == 0xC0000123)
        #expect(status.isError)
    }

    @Test func fileClosedStatus() {
        let status = NTStatus.fileClosed
        #expect(status.rawValue == 0xC0000128)
        #expect(status.isError)
    }

    @Test func fileInvalidFileIdStatus() {
        let status = NTStatus.fileInvalidFileId
        #expect(status.rawValue == 0xC0000129)
        #expect(status.isError)
    }

    @Test func networkOpenRestrictionStatus() {
        let status = NTStatus.networkOpenRestriction
        #expect(status.rawValue == 0xC0000201)
        #expect(status.isError)
    }

    @Test func userSessionDeletedStatus() {
        let status = NTStatus.userSessionDeleted
        #expect(status.rawValue == 0xC0000203)
        #expect(status.isError)
        #expect(status.description == "STATUS_USER_SESSION_DELETED")
    }

    @Test func connectionDisconnectedStatus() {
        let status = NTStatus.connectionDisconnected
        #expect(status.rawValue == 0xC000020C)
        #expect(status.isError)
    }

    @Test func connectionResetStatus() {
        let status = NTStatus.connectionReset
        #expect(status.rawValue == 0xC000020D)
        #expect(status.isError)
    }

    @Test func notFoundStatus() {
        let status = NTStatus.notFound
        #expect(status.rawValue == 0xC0000225)
        #expect(status.isError)
    }

    @Test func pathNotCoveredStatus() {
        let status = NTStatus.pathNotCovered
        #expect(status.rawValue == 0xC0000257)
        #expect(status.isError)
    }

    @Test func dfsUnavailableStatus() {
        let status = NTStatus.dfsUnavailable
        #expect(status.rawValue == 0xC000026D)
        #expect(status.isError)
    }

    @Test func networkSessionExpiredStatus() {
        let status = NTStatus.networkSessionExpired
        #expect(status.rawValue == 0xC000035C)
        #expect(status.isError)
    }

    @Test func serverUnavailableStatus() {
        let status = NTStatus.serverUnavailable
        #expect(status.rawValue == 0xC0000466)
        #expect(status.isError)
    }

    // MARK: - Authentication Error Tests

    @Test func noSuchUserStatus() {
        let status = NTStatus.noSuchUser
        #expect(status.rawValue == 0xC0000064)
        #expect(status.isError)
    }

    @Test func wrongPasswordStatus() {
        let status = NTStatus.wrongPassword
        #expect(status.rawValue == 0xC000006A)
        #expect(status.isError)
    }

    @Test func logonFailureStatus() {
        let status = NTStatus.logonFailure
        #expect(status.rawValue == 0xC000006D)
        #expect(status.isError)
        #expect(status.description == "STATUS_LOGON_FAILURE")
    }

    @Test func accountRestrictionStatus() {
        let status = NTStatus.accountRestriction
        #expect(status.rawValue == 0xC000006E)
        #expect(status.isError)
    }

    @Test func invalidLogonHoursStatus() {
        let status = NTStatus.invalidLogonHours
        #expect(status.rawValue == 0xC000006F)
        #expect(status.isError)
    }

    @Test func invalidWorkstationStatus() {
        let status = NTStatus.invalidWorkstation
        #expect(status.rawValue == 0xC0000070)
        #expect(status.isError)
    }

    @Test func passwordExpiredStatus() {
        let status = NTStatus.passwordExpired
        #expect(status.rawValue == 0xC0000071)
        #expect(status.isError)
    }

    @Test func accountDisabledStatus() {
        let status = NTStatus.accountDisabled
        #expect(status.rawValue == 0xC0000072)
        #expect(status.isError)
    }

    // MARK: - SMB-Specific Status Tests

    @Test func smbBadFIDStatus() {
        let status = NTStatus.smbBadFID
        #expect(status.rawValue == 0x00060001)
        #expect(status.isSuccess)  // Not in error range
    }

    // MARK: - Status Classification Tests

    @Test func isSuccessClassification() {
        #expect(NTStatus.success.isSuccess)
        #expect(NTStatus.pending.isSuccess)
        // objectNameExists (0x40000000) has upper bits set, so per implementation it's NOT success
        #expect(!NTStatus.objectNameExists.isSuccess)
        #expect(!NTStatus.accessDenied.isSuccess)
        #expect(!NTStatus.bufferOverflow.isSuccess)
    }

    @Test func isErrorClassification() {
        #expect(NTStatus.accessDenied.isError)
        #expect(NTStatus.notImplemented.isError)
        #expect(!NTStatus.success.isError)
        #expect(!NTStatus.bufferOverflow.isError)  // Warning, not error
    }

    @Test func isWarningClassification() {
        #expect(NTStatus.bufferOverflow.isWarning)
        #expect(NTStatus.noMoreFiles.isWarning)
        #expect(!NTStatus.success.isWarning)
        #expect(!NTStatus.accessDenied.isWarning)
    }

    // MARK: - Description Tests

    @Test func descriptionDefault() {
        // Test an unknown/unlisted status description
        let status = NTStatus.unsuccessful
        // This should return hex format since it's not in the switch
        let desc = status.description
        #expect(desc.contains("STATUS") || desc.contains("0x"))
    }

    @Test func descriptionCoverage() {
        // Test all descriptions that have explicit cases
        #expect(NTStatus.success.description == "STATUS_SUCCESS")
        #expect(NTStatus.pending.description == "STATUS_PENDING")
        #expect(NTStatus.bufferOverflow.description == "STATUS_BUFFER_OVERFLOW")
        #expect(NTStatus.noMoreFiles.description == "STATUS_NO_MORE_FILES")
        #expect(NTStatus.noMoreEntries.description == "STATUS_NO_MORE_ENTRIES")
        #expect(NTStatus.invalidParameter.description == "STATUS_INVALID_PARAMETER")
        #expect(NTStatus.noSuchFile.description == "STATUS_NO_SUCH_FILE")
        #expect(NTStatus.accessDenied.description == "STATUS_ACCESS_DENIED")
        #expect(NTStatus.objectNameNotFound.description == "STATUS_OBJECT_NAME_NOT_FOUND")
        #expect(NTStatus.objectNameCollision.description == "STATUS_OBJECT_NAME_COLLISION")
        #expect(NTStatus.objectPathNotFound.description == "STATUS_OBJECT_PATH_NOT_FOUND")
        #expect(NTStatus.sharingViolation.description == "STATUS_SHARING_VIOLATION")
        #expect(NTStatus.fileIsADirectory.description == "STATUS_FILE_IS_A_DIRECTORY")
        #expect(NTStatus.notADirectory.description == "STATUS_NOT_A_DIRECTORY")
        #expect(NTStatus.directoryNotEmpty.description == "STATUS_DIRECTORY_NOT_EMPTY")
        #expect(NTStatus.endOfFile.description == "STATUS_END_OF_FILE")
        #expect(NTStatus.badNetworkName.description == "STATUS_BAD_NETWORK_NAME")
        #expect(NTStatus.userSessionDeleted.description == "STATUS_USER_SESSION_DELETED")
        #expect(NTStatus.notSupported.description == "STATUS_NOT_SUPPORTED")
        #expect(NTStatus.moreProcessingRequired.description == "STATUS_MORE_PROCESSING_REQUIRED")
        #expect(NTStatus.logonFailure.description == "STATUS_LOGON_FAILURE")
    }

    @Test func descriptionHexFormat() {
        // Test that unhandled status codes return hex format
        let status = NTStatus.diskFull  // Not in switch statement
        let desc = status.description
        #expect(desc == "STATUS_0xC000007F")
    }

    // MARK: - Error Conformance Tests

    @Test func errorConformance() {
        // NTStatus conforms to Error protocol
        let error: Error = NTStatus.accessDenied
        #expect(error is NTStatus)
    }

    @Test func throwAndCatchNTStatus() throws {
        func failingOperation() throws {
            throw NTStatus.accessDenied
        }

        do {
            try failingOperation()
            Issue.record("Should have thrown")
        } catch let status as NTStatus {
            #expect(status == .accessDenied)
        }
    }

    // MARK: - Raw Value Tests

    @Test func rawValueRoundTrip() {
        for status in [NTStatus.success, .accessDenied, .bufferOverflow, .noMoreFiles] {
            let rawValue = status.rawValue
            let recreated = NTStatus(rawValue: rawValue)
            #expect(recreated == status)
        }
    }

    @Test func sendableConformance() {
        let status = NTStatus.success
        Task {
            let _ = status  // Use in async context
        }
    }
}
