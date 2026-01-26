// AFPErrorsTests.swift
// Tests
//
// Unit tests for AFP error handling

import Testing
import Foundation
@testable import AFPProtocol

@Suite(.serialized) struct AFPErrorsTests {

    // MARK: - AFPError Construction Tests

    @Test func afpErrorNotConnected() {
        let error = AFPError.notConnected
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Not connected") ?? false)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test func afpErrorConnectionFailed() {
        let underlying = NSError(domain: "test", code: 1, userInfo: nil)
        let error = AFPError.connectionFailed(underlying: underlying)
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Connection failed") ?? false)
        #expect(error.resultCode == nil)
    }

    @Test func afpErrorProtocolError() {
        let error = AFPError.protocolError("Invalid packet")
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Protocol error") ?? false)
        #expect(error.errorDescription?.contains("Invalid packet") ?? false)
    }

    @Test func afpErrorUnsupportedVersion() {
        let error = AFPError.unsupportedVersion("AFP 99.0")
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Unsupported AFP version") ?? false)
        #expect(error.errorDescription?.contains("AFP 99.0") ?? false)
    }

    @Test func afpErrorUnsupportedUAM() {
        let error = AFPError.unsupportedUAM("Kerberos")
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Unsupported authentication") ?? false)
        #expect(error.errorDescription?.contains("Kerberos") ?? false)
    }

    @Test func afpErrorAuthenticationFailed() {
        let error = AFPError.authenticationFailed("Invalid password")
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Authentication failed") ?? false)
        #expect(error.errorDescription?.contains("Invalid password") ?? false)
    }

    @Test func afpErrorReadOnlyMode() {
        let error = AFPError.readOnlyMode
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("read-only") ?? false)
    }

    // MARK: - AFP Error Code Tests

    @Test func afpErrorFromCode() {
        let error = AFPError(code: -5000)
        #expect(error.resultCode == -5000)
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("Access denied") ?? false)
    }

    @Test func afpErrorFromCodeWithPayload() {
        let payload = Data([0x01, 0x02, 0x03])
        let error = AFPError(code: -5018, payload: payload)
        #expect(error.resultCode == -5018)
        #expect(error.responsePayload == payload)
    }

    @Test func afpErrorCodeFromEnum() {
        let error = AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(error.resultCode == -5018)
    }

    // MARK: - Boolean Check Tests

    @Test func isAuthContinue() {
        let authContinueError = AFPError(code: AFPResultCode.authContinue.rawValue)
        #expect(authContinueError.isAuthContinue)

        let otherError = AFPError(code: AFPResultCode.accessDenied.rawValue)
        #expect(!otherError.isAuthContinue)

        let nonAFPError = AFPError.notConnected
        #expect(!nonAFPError.isAuthContinue)
    }

    @Test func isNotFound() {
        let objectNotFound = AFPError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(objectNotFound.isNotFound)

        let itemNotFound = AFPError(code: AFPResultCode.itemNotFound.rawValue)
        #expect(itemNotFound.isNotFound)

        let otherError = AFPError(code: AFPResultCode.accessDenied.rawValue)
        #expect(!otherError.isNotFound)

        let nonAFPError = AFPError.notConnected
        #expect(!nonAFPError.isNotFound)
    }

    @Test func isAccessDenied() {
        let accessDenied = AFPError(code: AFPResultCode.accessDenied.rawValue)
        #expect(accessDenied.isAccessDenied)

        let otherError = AFPError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(!otherError.isAccessDenied)

        let nonAFPError = AFPError.notConnected
        #expect(!nonAFPError.isAccessDenied)
    }

    @Test func isFileExists() {
        let fileExists = AFPError(code: AFPResultCode.objectExists.rawValue)
        #expect(fileExists.isFileExists)

        let otherError = AFPError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(!otherError.isFileExists)

        let nonAFPError = AFPError.notConnected
        #expect(!nonAFPError.isFileExists)
    }

    // MARK: - Posix Error Conversion Tests

    @Test func posixErrorAccessDenied() {
        let error = AFPError(code: AFPResultCode.accessDenied.rawValue)
        #expect(error.posixError == EACCES)
    }

    @Test func posixErrorNotFound() {
        let objectNotFound = AFPError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(objectNotFound.posixError == ENOENT)

        let itemNotFound = AFPError(code: AFPResultCode.itemNotFound.rawValue)
        #expect(itemNotFound.posixError == ENOENT)

        let dirNotFound = AFPError(code: AFPResultCode.dirNotFound.rawValue)
        #expect(dirNotFound.posixError == ENOENT)
    }

    @Test func posixErrorExists() {
        let error = AFPError(code: AFPResultCode.objectExists.rawValue)
        #expect(error.posixError == EEXIST)
    }

    @Test func posixErrorDirNotEmpty() {
        let error = AFPError(code: AFPResultCode.dirNotEmpty.rawValue)
        #expect(error.posixError == ENOTEMPTY)
    }

    @Test func posixErrorDiskFull() {
        let error = AFPError(code: AFPResultCode.diskFull.rawValue)
        #expect(error.posixError == ENOSPC)
    }

    @Test func posixErrorFileBusy() {
        let error = AFPError(code: AFPResultCode.fileBusy.rawValue)
        #expect(error.posixError == EBUSY)
    }

    @Test func posixErrorVolLocked() {
        let volLocked = AFPError(code: AFPResultCode.volLocked.rawValue)
        #expect(volLocked.posixError == EROFS)

        let objectLocked = AFPError(code: AFPResultCode.objectLocked.rawValue)
        #expect(objectLocked.posixError == EROFS)
    }

    @Test func posixErrorParamErr() {
        let error = AFPError(code: AFPResultCode.paramErr.rawValue)
        #expect(error.posixError == EINVAL)
    }

    @Test func posixErrorDenyConflict() {
        let error = AFPError(code: AFPResultCode.denyConflict.rawValue)
        #expect(error.posixError == EAGAIN)
    }

    @Test func posixErrorCantMove() {
        let cantMove = AFPError(code: AFPResultCode.cantMove.rawValue)
        #expect(cantMove.posixError == EXDEV)

        let cantRename = AFPError(code: AFPResultCode.cantRename.rawValue)
        #expect(cantRename.posixError == EXDEV)
    }

    @Test func posixErrorTooManyFilesOpen() {
        let error = AFPError(code: AFPResultCode.tooManyFilesOpen.rawValue)
        #expect(error.posixError == EMFILE)
    }

    @Test func posixErrorUserNotAuth() {
        let error = AFPError(code: AFPResultCode.userNotAuth.rawValue)
        #expect(error.posixError == EPERM)
    }

    @Test func posixErrorCallNotSupported() {
        let error = AFPError(code: AFPResultCode.callNotSupported.rawValue)
        #expect(error.posixError == ENOTSUP)
    }

    @Test func posixErrorEOF() {
        let error = AFPError(code: AFPResultCode.eofErr.rawValue)
        #expect(error.posixError == 0)  // EOF is not an error
    }

    @Test func posixErrorNonAFP() {
        let error = AFPError.notConnected
        #expect(error.posixError == ECONNRESET)
    }

    @Test func posixErrorUnknownCode() {
        // Use a code that doesn't have a specific mapping
        let error = AFPError(code: -9999)
        #expect(error.posixError == EIO)  // Default to I/O error
    }

    @Test func posixErrorObjectTypeErr() {
        let error = AFPError(code: AFPResultCode.objectTypeErr.rawValue)
        // objectTypeErr maps to platform-specific errno (EFTYPE on macOS, EIO on Linux)
        // Just verify it returns a non-zero errno
        #expect(error.posixError != 0)
    }

    // MARK: - AFPResultCode Tests

    @Test func afpResultCodeDescriptions() {
        #expect(AFPResultCode.noError.description == "No error")
        #expect(AFPResultCode.accessDenied.description == "Access denied")
        #expect(AFPResultCode.authContinue.description == "Authentication continuation required")
        #expect(AFPResultCode.badUAM.description == "Invalid user authentication method")
        #expect(AFPResultCode.badVersNum.description == "Unsupported AFP version")
        #expect(AFPResultCode.bitmapErr.description == "Invalid bitmap")
        #expect(AFPResultCode.cantMove.description == "Cannot move")
        #expect(AFPResultCode.denyConflict.description == "Sharing mode conflict")
        #expect(AFPResultCode.dirNotEmpty.description == "Directory not empty")
        #expect(AFPResultCode.diskFull.description == "Disk full")
        #expect(AFPResultCode.eofErr.description == "End of file")
        #expect(AFPResultCode.fileBusy.description == "File busy")
        #expect(AFPResultCode.flatVol.description == "Volume is flat (non-hierarchical)")
        #expect(AFPResultCode.itemNotFound.description == "Item not found")
        #expect(AFPResultCode.lockErr.description == "Lock error")
        #expect(AFPResultCode.miscErr.description == "Miscellaneous error")
        #expect(AFPResultCode.noMoreLocks.description == "No more locks available")
        #expect(AFPResultCode.noServer.description == "No server")
        #expect(AFPResultCode.objectExists.description == "Object already exists")
        #expect(AFPResultCode.objectNotFound.description == "Object not found")
        #expect(AFPResultCode.paramErr.description == "Parameter error")
        #expect(AFPResultCode.rangeNotLocked.description == "Range not locked")
        #expect(AFPResultCode.rangeOverlap.description == "Range overlap")
        #expect(AFPResultCode.sessClsd.description == "Session closed")
        #expect(AFPResultCode.userNotAuth.description == "User not authenticated")
        #expect(AFPResultCode.callNotSupported.description == "Call not supported")
        #expect(AFPResultCode.objectTypeErr.description == "Object type error")
        #expect(AFPResultCode.tooManyFilesOpen.description == "Too many files open")
        #expect(AFPResultCode.serverGoingDown.description == "Server going down")
        #expect(AFPResultCode.cantRename.description == "Cannot rename")
        #expect(AFPResultCode.dirNotFound.description == "Directory not found")
        #expect(AFPResultCode.iconTypeErr.description == "Icon type error")
        #expect(AFPResultCode.volLocked.description == "Volume locked")
        #expect(AFPResultCode.objectLocked.description == "Object locked")
        #expect(AFPResultCode.containsSharedErr.description == "Contains shared folder")
        #expect(AFPResultCode.idNotFound.description == "ID not found")
        #expect(AFPResultCode.idExists.description == "ID already exists")
        #expect(AFPResultCode.diffVolErr.description == "Different volume")
        #expect(AFPResultCode.catalogChanged.description == "Catalog changed")
        #expect(AFPResultCode.sameObjectErr.description == "Same object")
        #expect(AFPResultCode.badIDErr.description == "Invalid ID")
        #expect(AFPResultCode.pwdSameErr.description == "Password same as old")
        #expect(AFPResultCode.pwdTooShortErr.description == "Password too short")
        #expect(AFPResultCode.pwdExpiredErr.description == "Password expired")
        #expect(AFPResultCode.insideSharedErr.description == "Inside shared folder")
        #expect(AFPResultCode.insideTrashErr.description == "Inside trash")
        #expect(AFPResultCode.pwdNeedsChangeErr.description == "Password needs change")
        #expect(AFPResultCode.pwdPolicyErr.description == "Password policy violation")
        #expect(AFPResultCode.alreadyMounted.description == "Volume already mounted")
        #expect(AFPResultCode.syncErr.description == "Sync error")
        #expect(AFPResultCode.cantSetUnixInfo.description == "Cannot set Unix info")
        #expect(AFPResultCode.cantMountVolume.description == "Cannot mount volume")
    }

    @Test func afpResultCodeRawValues() {
        #expect(AFPResultCode.noError.rawValue == 0)
        #expect(AFPResultCode.accessDenied.rawValue == -5000)
        #expect(AFPResultCode.authContinue.rawValue == -5001)
        #expect(AFPResultCode.objectNotFound.rawValue == -5018)
        #expect(AFPResultCode.cantMountVolume.rawValue == -5063)
    }

    @Test func afpResultCodeFromRawValue() {
        let code = AFPResultCode(rawValue: -5000)
        #expect(code == .accessDenied)

        let unknownCode = AFPResultCode(rawValue: -9999)
        #expect(unknownCode == nil)
    }

    // MARK: - Error Description with Unknown Code

    @Test func afpErrorDescriptionUnknownCode() {
        let error = AFPError(code: -9999)
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.contains("-9999") ?? false)
        #expect(error.errorDescription?.contains("Unknown") ?? false)
    }
}
