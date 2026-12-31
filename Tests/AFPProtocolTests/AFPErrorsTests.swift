// AFPErrorsTests.swift
// AfterTalk Tests
//
// Tests for AFP error enums and their properties

import Testing
import Foundation
@testable import AFPProtocol
import AppleTalkCore

// MARK: - AFPError Tests

@Suite("AFP Error Tests")
struct AFPErrorTests {

    // MARK: - Error Case Construction Tests

    @Test("Not connected error")
    func notConnectedError() {
        let error = AFPError.notConnected
        #expect(error.errorDescription?.contains("Not connected") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("Connection failed error with underlying error")
    func connectionFailedError() {
        struct TestError: Error, LocalizedError {
            var errorDescription: String? { "Test underlying error" }
        }

        let underlying = TestError()
        let error = AFPError.connectionFailed(underlying: underlying)
        #expect(error.errorDescription?.contains("Connection failed") == true)
        #expect(error.errorDescription?.contains("Test underlying error") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("Protocol error with message")
    func protocolError() {
        let error = AFPError.protocolError("Invalid packet format")
        #expect(error.errorDescription?.contains("Protocol error") == true)
        #expect(error.errorDescription?.contains("Invalid packet format") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("Unsupported version error")
    func unsupportedVersionError() {
        let error = AFPError.unsupportedVersion("AFP 3.5")
        #expect(error.errorDescription?.contains("Unsupported AFP version") == true)
        #expect(error.errorDescription?.contains("AFP 3.5") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("Unsupported UAM error")
    func unsupportedUAMError() {
        let error = AFPError.unsupportedUAM("Kerberos")
        #expect(error.errorDescription?.contains("Unsupported authentication method") == true)
        #expect(error.errorDescription?.contains("Kerberos") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("Authentication failed error")
    func authenticationFailedError() {
        let error = AFPError.authenticationFailed("Invalid credentials")
        #expect(error.errorDescription?.contains("Authentication failed") == true)
        #expect(error.errorDescription?.contains("Invalid credentials") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("Read only mode error")
    func readOnlyModeError() {
        let error = AFPError.readOnlyMode
        #expect(error.errorDescription?.contains("read-only") == true)
        #expect(error.resultCode == nil)
        #expect(error.responsePayload == nil)
    }

    @Test("AFP error with code only")
    func afpErrorWithCodeOnly() {
        let error = AFPError.afpError(code: -5000)
        #expect(error.resultCode == -5000)
        #expect(error.responsePayload == Data())
        #expect(error.errorDescription?.contains("-5000") == true)
        #expect(error.errorDescription?.contains("Access denied") == true)
    }

    @Test("AFP error with code and payload")
    func afpErrorWithCodeAndPayload() {
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let error = AFPError.afpError(code: -5018, payload: payload)
        #expect(error.resultCode == -5018)
        #expect(error.responsePayload == payload)
    }

    @Test("AFP error initializer")
    func afpErrorInitializer() {
        let error = AFPError(code: -5001)
        #expect(error.resultCode == -5001)
        #expect(error.responsePayload == Data())

        let payload = Data([0xAB, 0xCD])
        let errorWithPayload = AFPError(code: -5002, payload: payload)
        #expect(errorWithPayload.resultCode == -5002)
        #expect(errorWithPayload.responsePayload == payload)
    }

    // MARK: - Boolean Helper Property Tests

    @Test("isAuthContinue property")
    func isAuthContinueProperty() {
        // True cases
        let authContinue = AFPError.afpError(code: AFPResultCode.authContinue.rawValue)
        #expect(authContinue.isAuthContinue)

        // False cases
        let accessDenied = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        #expect(!accessDenied.isAuthContinue)

        let notConnected = AFPError.notConnected
        #expect(!notConnected.isAuthContinue)

        let protocolError = AFPError.protocolError("test")
        #expect(!protocolError.isAuthContinue)
    }

    @Test("isNotFound property")
    func isNotFoundProperty() {
        // True cases
        let objectNotFound = AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(objectNotFound.isNotFound)

        let itemNotFound = AFPError.afpError(code: AFPResultCode.itemNotFound.rawValue)
        #expect(itemNotFound.isNotFound)

        // False cases
        let accessDenied = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        #expect(!accessDenied.isNotFound)

        let dirNotFound = AFPError.afpError(code: AFPResultCode.dirNotFound.rawValue)
        #expect(!dirNotFound.isNotFound)  // dirNotFound is different from objectNotFound/itemNotFound

        let notConnected = AFPError.notConnected
        #expect(!notConnected.isNotFound)
    }

    @Test("isAccessDenied property")
    func isAccessDeniedProperty() {
        // True case
        let accessDenied = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        #expect(accessDenied.isAccessDenied)

        // False cases
        let objectNotFound = AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(!objectNotFound.isAccessDenied)

        let userNotAuth = AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        #expect(!userNotAuth.isAccessDenied)  // userNotAuth is different from accessDenied

        let notConnected = AFPError.notConnected
        #expect(!notConnected.isAccessDenied)
    }

    @Test("isFileExists property")
    func isFileExistsProperty() {
        // True case
        let objectExists = AFPError.afpError(code: AFPResultCode.objectExists.rawValue)
        #expect(objectExists.isFileExists)

        // False cases
        let idExists = AFPError.afpError(code: AFPResultCode.idExists.rawValue)
        #expect(!idExists.isFileExists)  // idExists is different from objectExists

        let accessDenied = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        #expect(!accessDenied.isFileExists)

        let authenticationFailed = AFPError.authenticationFailed("test")
        #expect(!authenticationFailed.isFileExists)
    }

    // MARK: - POSIX Error Mapping Tests

    @Test("POSIX error for non-AFP errors maps to specific errnos")
    func posixErrorForNonAFPErrors() {
        #expect(AFPError.notConnected.posixError == ENOTCONN)
        #expect(AFPError.connectionFailed(underlying: NSError(domain: "", code: 0)).posixError == ECONNRESET)
        #expect(AFPError.protocolError("test").posixError == EIO)
        #expect(AFPError.unsupportedVersion("test").posixError == ENOTSUP)
        #expect(AFPError.unsupportedUAM("test").posixError == ENOTSUP)
        #expect(AFPError.authenticationFailed("test").posixError == EACCES)
        #expect(AFPError.readOnlyMode.posixError == EROFS)
    }

    @Test("POSIX error mapping: accessDenied to EACCES")
    func posixAccessDenied() {
        let error = AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        #expect(error.posixError == EACCES)
    }

    @Test("POSIX error mapping: objectNotFound to ENOENT")
    func posixObjectNotFound() {
        let error = AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        #expect(error.posixError == ENOENT)
    }

    @Test("POSIX error mapping: itemNotFound to ENOENT")
    func posixItemNotFound() {
        let error = AFPError.afpError(code: AFPResultCode.itemNotFound.rawValue)
        #expect(error.posixError == ENOENT)
    }

    @Test("POSIX error mapping: dirNotFound to ENOENT")
    func posixDirNotFound() {
        let error = AFPError.afpError(code: AFPResultCode.dirNotFound.rawValue)
        #expect(error.posixError == ENOENT)
    }

    @Test("POSIX error mapping: objectExists to EEXIST")
    func posixObjectExists() {
        let error = AFPError.afpError(code: AFPResultCode.objectExists.rawValue)
        #expect(error.posixError == EEXIST)
    }

    @Test("POSIX error mapping: dirNotEmpty to ENOTEMPTY")
    func posixDirNotEmpty() {
        let error = AFPError.afpError(code: AFPResultCode.dirNotEmpty.rawValue)
        #expect(error.posixError == ENOTEMPTY)
    }

    @Test("POSIX error mapping: diskFull to ENOSPC")
    func posixDiskFull() {
        let error = AFPError.afpError(code: AFPResultCode.diskFull.rawValue)
        #expect(error.posixError == ENOSPC)
    }

    @Test("POSIX error mapping: fileBusy to EBUSY")
    func posixFileBusy() {
        let error = AFPError.afpError(code: AFPResultCode.fileBusy.rawValue)
        #expect(error.posixError == EBUSY)
    }

    @Test("POSIX error mapping: volLocked to EROFS")
    func posixVolLocked() {
        let error = AFPError.afpError(code: AFPResultCode.volLocked.rawValue)
        #expect(error.posixError == EROFS)
    }

    @Test("POSIX error mapping: objectLocked to EROFS")
    func posixObjectLocked() {
        let error = AFPError.afpError(code: AFPResultCode.objectLocked.rawValue)
        #expect(error.posixError == EROFS)
    }

    @Test("POSIX error mapping: paramErr to EINVAL")
    func posixParamErr() {
        let error = AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        #expect(error.posixError == EINVAL)
    }

    @Test("POSIX error mapping: denyConflict to EAGAIN")
    func posixDenyConflict() {
        let error = AFPError.afpError(code: AFPResultCode.denyConflict.rawValue)
        #expect(error.posixError == EAGAIN)
    }

    @Test("POSIX error mapping: cantMove to EXDEV")
    func posixCantMove() {
        let error = AFPError.afpError(code: AFPResultCode.cantMove.rawValue)
        #expect(error.posixError == EXDEV)
    }

    @Test("POSIX error mapping: cantRename to EXDEV")
    func posixCantRename() {
        let error = AFPError.afpError(code: AFPResultCode.cantRename.rawValue)
        #expect(error.posixError == EXDEV)
    }

    @Test("POSIX error mapping: tooManyFilesOpen to EMFILE")
    func posixTooManyFilesOpen() {
        let error = AFPError.afpError(code: AFPResultCode.tooManyFilesOpen.rawValue)
        #expect(error.posixError == EMFILE)
    }

    @Test("POSIX error mapping: userNotAuth to EPERM")
    func posixUserNotAuth() {
        let error = AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        #expect(error.posixError == EPERM)
    }

    @Test("POSIX error mapping: callNotSupported to ENOTSUP")
    func posixCallNotSupported() {
        let error = AFPError.afpError(code: AFPResultCode.callNotSupported.rawValue)
        #expect(error.posixError == ENOTSUP)
    }

    @Test("POSIX error mapping: sessClsd to ENOTCONN and diffVolErr to EXDEV")
    func posixSessionClosedAndDifferentVolume() {
        #expect(AFPError.afpError(code: AFPResultCode.sessClsd.rawValue).posixError == ENOTCONN)
        #expect(AFPError.afpError(code: AFPResultCode.diffVolErr.rawValue).posixError == EXDEV)
    }

    @Test("POSIX error mapping: objectTypeErr to platform-specific errno")
    func posixObjectTypeErr() {
        let error = AFPError.afpError(code: AFPResultCode.objectTypeErr.rawValue)
        #expect(error.posixError == PlatformFactory.objectTypeErrno)
    }

    @Test("POSIX error mapping: eofErr to 0")
    func posixEofErr() {
        let error = AFPError.afpError(code: AFPResultCode.eofErr.rawValue)
        #expect(error.posixError == 0)  // EOF is not an error
    }

    @Test("POSIX error mapping: unknown error to EIO")
    func posixUnknownError() {
        let error = AFPError.afpError(code: -9999)
        #expect(error.posixError == EIO)
    }

    @Test("POSIX error mapping: noError to 0")
    func posixNoError() {
        let error = AFPError.afpError(code: AFPResultCode.noError.rawValue)
        #expect(error.posixError == 0)
    }

    // MARK: - Error Description Tests

    @Test("Error description includes result code description for known codes")
    func errorDescriptionKnownCode() {
        let error = AFPError.afpError(code: AFPResultCode.diskFull.rawValue)
        let description = error.errorDescription ?? ""
        #expect(description.contains("Disk full"))
    }

    @Test("Error description includes 'Unknown' for unknown codes")
    func errorDescriptionUnknownCode() {
        let error = AFPError.afpError(code: -9999)
        let description = error.errorDescription ?? ""
        #expect(description.contains("-9999"))
        #expect(description.contains("Unknown"))
    }

    // MARK: - Error Protocol Conformance Tests

    @Test("AFPError conforms to Error")
    func errorConformance() {
        let error: any Error = AFPError.accessDenied
        #expect(error is AFPError)
    }

    @Test("AFPError conforms to LocalizedError")
    func localizedErrorConformance() {
        let error: any LocalizedError = AFPError.notConnected
        #expect(error.errorDescription != nil)
    }

    @Test("Throwing and catching AFPError")
    func throwAndCatchAFPError() throws {
        func failingOperation() throws {
            throw AFPError.afpError(code: -5000)
        }

        do {
            try failingOperation()
            Issue.record("Should have thrown")
        } catch let afpError as AFPError {
            #expect(afpError.resultCode == -5000)
            #expect(afpError.isAccessDenied)
        }
    }
}

// MARK: - AFPResultCode Tests

@Suite("AFP Result Code Tests")
struct AFPResultCodeTests {

    // MARK: - Success Code Tests

    @Test("noError code")
    func noErrorCode() {
        let code = AFPResultCode.noError
        #expect(code.rawValue == 0)
        #expect(code.description == "No error")
    }

    // MARK: - General Error Code Tests (-5000 to -5049)

    @Test("accessDenied code")
    func accessDeniedCode() {
        let code = AFPResultCode.accessDenied
        #expect(code.rawValue == -5000)
        #expect(code.description == "Access denied")
    }

    @Test("authContinue code")
    func authContinueCode() {
        let code = AFPResultCode.authContinue
        #expect(code.rawValue == -5001)
        #expect(code.description == "Authentication continuation required")
    }

    @Test("badUAM code")
    func badUAMCode() {
        let code = AFPResultCode.badUAM
        #expect(code.rawValue == -5002)
        #expect(code.description == "Invalid user authentication method")
    }

    @Test("badVersNum code")
    func badVersNumCode() {
        let code = AFPResultCode.badVersNum
        #expect(code.rawValue == -5003)
        #expect(code.description == "Unsupported AFP version")
    }

    @Test("bitmapErr code")
    func bitmapErrCode() {
        let code = AFPResultCode.bitmapErr
        #expect(code.rawValue == -5004)
        #expect(code.description == "Invalid bitmap")
    }

    @Test("cantMove code")
    func cantMoveCode() {
        let code = AFPResultCode.cantMove
        #expect(code.rawValue == -5005)
        #expect(code.description == "Cannot move")
    }

    @Test("denyConflict code")
    func denyConflictCode() {
        let code = AFPResultCode.denyConflict
        #expect(code.rawValue == -5006)
        #expect(code.description == "Sharing mode conflict")
    }

    @Test("dirNotEmpty code")
    func dirNotEmptyCode() {
        let code = AFPResultCode.dirNotEmpty
        #expect(code.rawValue == -5007)
        #expect(code.description == "Directory not empty")
    }

    @Test("diskFull code")
    func diskFullCode() {
        let code = AFPResultCode.diskFull
        #expect(code.rawValue == -5008)
        #expect(code.description == "Disk full")
    }

    @Test("eofErr code")
    func eofErrCode() {
        let code = AFPResultCode.eofErr
        #expect(code.rawValue == -5009)
        #expect(code.description == "End of file")
    }

    @Test("fileBusy code")
    func fileBusyCode() {
        let code = AFPResultCode.fileBusy
        #expect(code.rawValue == -5010)
        #expect(code.description == "File busy")
    }

    @Test("flatVol code")
    func flatVolCode() {
        let code = AFPResultCode.flatVol
        #expect(code.rawValue == -5011)
        #expect(code.description == "Volume is flat (non-hierarchical)")
    }

    @Test("itemNotFound code")
    func itemNotFoundCode() {
        let code = AFPResultCode.itemNotFound
        #expect(code.rawValue == -5012)
        #expect(code.description == "Item not found")
    }

    @Test("lockErr code")
    func lockErrCode() {
        let code = AFPResultCode.lockErr
        #expect(code.rawValue == -5013)
        #expect(code.description == "Lock error")
    }

    @Test("miscErr code")
    func miscErrCode() {
        let code = AFPResultCode.miscErr
        #expect(code.rawValue == -5014)
        #expect(code.description == "Miscellaneous error")
    }

    @Test("noMoreLocks code")
    func noMoreLocksCode() {
        let code = AFPResultCode.noMoreLocks
        #expect(code.rawValue == -5015)
        #expect(code.description == "No more locks available")
    }

    @Test("noServer code")
    func noServerCode() {
        let code = AFPResultCode.noServer
        #expect(code.rawValue == -5016)
        #expect(code.description == "No server")
    }

    @Test("objectExists code")
    func objectExistsCode() {
        let code = AFPResultCode.objectExists
        #expect(code.rawValue == -5017)
        #expect(code.description == "Object already exists")
    }

    @Test("objectNotFound code")
    func objectNotFoundCode() {
        let code = AFPResultCode.objectNotFound
        #expect(code.rawValue == -5018)
        #expect(code.description == "Object not found")
    }

    @Test("paramErr code")
    func paramErrCode() {
        let code = AFPResultCode.paramErr
        #expect(code.rawValue == -5019)
        #expect(code.description == "Parameter error")
    }

    @Test("rangeNotLocked code")
    func rangeNotLockedCode() {
        let code = AFPResultCode.rangeNotLocked
        #expect(code.rawValue == -5020)
        #expect(code.description == "Range not locked")
    }

    @Test("rangeOverlap code")
    func rangeOverlapCode() {
        let code = AFPResultCode.rangeOverlap
        #expect(code.rawValue == -5021)
        #expect(code.description == "Range overlap")
    }

    @Test("sessClsd code")
    func sessClsdCode() {
        let code = AFPResultCode.sessClsd
        #expect(code.rawValue == -5022)
        #expect(code.description == "Session closed")
    }

    @Test("userNotAuth code")
    func userNotAuthCode() {
        let code = AFPResultCode.userNotAuth
        #expect(code.rawValue == -5023)
        #expect(code.description == "User not authenticated")
    }

    @Test("callNotSupported code")
    func callNotSupportedCode() {
        let code = AFPResultCode.callNotSupported
        #expect(code.rawValue == -5024)
        #expect(code.description == "Call not supported")
    }

    @Test("objectTypeErr code")
    func objectTypeErrCode() {
        let code = AFPResultCode.objectTypeErr
        #expect(code.rawValue == -5025)
        #expect(code.description == "Object type error")
    }

    @Test("tooManyFilesOpen code")
    func tooManyFilesOpenCode() {
        let code = AFPResultCode.tooManyFilesOpen
        #expect(code.rawValue == -5026)
        #expect(code.description == "Too many files open")
    }

    @Test("serverGoingDown code")
    func serverGoingDownCode() {
        let code = AFPResultCode.serverGoingDown
        #expect(code.rawValue == -5027)
        #expect(code.description == "Server going down")
    }

    @Test("cantRename code")
    func cantRenameCode() {
        let code = AFPResultCode.cantRename
        #expect(code.rawValue == -5028)
        #expect(code.description == "Cannot rename")
    }

    @Test("dirNotFound code")
    func dirNotFoundCode() {
        let code = AFPResultCode.dirNotFound
        #expect(code.rawValue == -5029)
        #expect(code.description == "Directory not found")
    }

    @Test("iconTypeErr code")
    func iconTypeErrCode() {
        let code = AFPResultCode.iconTypeErr
        #expect(code.rawValue == -5030)
        #expect(code.description == "Icon type error")
    }

    @Test("volLocked code")
    func volLockedCode() {
        let code = AFPResultCode.volLocked
        #expect(code.rawValue == -5031)
        #expect(code.description == "Volume locked")
    }

    @Test("objectLocked code")
    func objectLockedCode() {
        let code = AFPResultCode.objectLocked
        #expect(code.rawValue == -5032)
        #expect(code.description == "Object locked")
    }

    @Test("containsSharedErr code")
    func containsSharedErrCode() {
        let code = AFPResultCode.containsSharedErr
        #expect(code.rawValue == -5033)
        #expect(code.description == "Contains shared folder")
    }

    @Test("idNotFound code")
    func idNotFoundCode() {
        let code = AFPResultCode.idNotFound
        #expect(code.rawValue == -5034)
        #expect(code.description == "ID not found")
    }

    @Test("idExists code")
    func idExistsCode() {
        let code = AFPResultCode.idExists
        #expect(code.rawValue == -5035)
        #expect(code.description == "ID already exists")
    }

    @Test("diffVolErr code")
    func diffVolErrCode() {
        let code = AFPResultCode.diffVolErr
        #expect(code.rawValue == -5036)
        #expect(code.description == "Different volume")
    }

    @Test("catalogChanged code")
    func catalogChangedCode() {
        let code = AFPResultCode.catalogChanged
        #expect(code.rawValue == -5037)
        #expect(code.description == "Catalog changed")
    }

    @Test("sameObjectErr code")
    func sameObjectErrCode() {
        let code = AFPResultCode.sameObjectErr
        #expect(code.rawValue == -5038)
        #expect(code.description == "Same object")
    }

    @Test("badIDErr code")
    func badIDErrCode() {
        let code = AFPResultCode.badIDErr
        #expect(code.rawValue == -5039)
        #expect(code.description == "Invalid ID")
    }

    @Test("pwdSameErr code")
    func pwdSameErrCode() {
        let code = AFPResultCode.pwdSameErr
        #expect(code.rawValue == -5040)
        #expect(code.description == "Password same as old")
    }

    @Test("pwdTooShortErr code")
    func pwdTooShortErrCode() {
        let code = AFPResultCode.pwdTooShortErr
        #expect(code.rawValue == -5041)
        #expect(code.description == "Password too short")
    }

    @Test("pwdExpiredErr code")
    func pwdExpiredErrCode() {
        let code = AFPResultCode.pwdExpiredErr
        #expect(code.rawValue == -5042)
        #expect(code.description == "Password expired")
    }

    @Test("insideSharedErr code")
    func insideSharedErrCode() {
        let code = AFPResultCode.insideSharedErr
        #expect(code.rawValue == -5043)
        #expect(code.description == "Inside shared folder")
    }

    @Test("insideTrashErr code")
    func insideTrashErrCode() {
        let code = AFPResultCode.insideTrashErr
        #expect(code.rawValue == -5044)
        #expect(code.description == "Inside trash")
    }

    @Test("pwdNeedsChangeErr code")
    func pwdNeedsChangeErrCode() {
        let code = AFPResultCode.pwdNeedsChangeErr
        #expect(code.rawValue == -5045)
        #expect(code.description == "Password needs change")
    }

    @Test("pwdPolicyErr code")
    func pwdPolicyErrCode() {
        let code = AFPResultCode.pwdPolicyErr
        #expect(code.rawValue == -5046)
        #expect(code.description == "Password policy violation")
    }

    /// Values from Apple's `MacErrors.h` (`afpAlreadyLoggedInErr` and following).
    @Test("Codes after the password errors", arguments: [
        (AFPResultCode.alreadyLoggedInErr, Int32(-5047), "Already logged in from another computer"),
        (.callNotAllowed, -5048, "Not allowed at the moment"),
        (.cantMountMoreServers, -5061, "Too many server connections"),
        (.alreadyMounted, -5062, "Volume already mounted"),
        (.sameNodeErr, -5063, "The server runs on this computer"),
    ])
    func lateCodes(code: AFPResultCode, value: Int32, description: String) {
        #expect(code.rawValue == value)
        #expect(code.description == description)
    }

    @Test("A server sends only error codes that are meant for clients")
    func serverErrors() {
        #expect(AFPResultCode(serverError: -5000) == .accessDenied)
        #expect(AFPResultCode(serverError: -5048) == .callNotAllowed)
        // Success, codes of the AppleShare client itself, and numbers that are no AFP code.
        for value in [0, -5061, -5062, -5063, -5049, -2, 7] as [Int32] {
            #expect(AFPResultCode(serverError: value) == nil, "\(value)")
        }
    }

    // MARK: - Raw Value Round Trip Tests

    @Test("Raw value round trip for all codes")
    func rawValueRoundTrip() {
        let allCodes: [AFPResultCode] = [
            .noError, .accessDenied, .authContinue, .badUAM, .badVersNum,
            .bitmapErr, .cantMove, .denyConflict, .dirNotEmpty, .diskFull,
            .eofErr, .fileBusy, .flatVol, .itemNotFound, .lockErr,
            .miscErr, .noMoreLocks, .noServer, .objectExists, .objectNotFound,
            .paramErr, .rangeNotLocked, .rangeOverlap, .sessClsd, .userNotAuth,
            .callNotSupported, .objectTypeErr, .tooManyFilesOpen, .serverGoingDown,
            .cantRename, .dirNotFound, .iconTypeErr, .volLocked, .objectLocked,
            .containsSharedErr, .idNotFound, .idExists, .diffVolErr, .catalogChanged,
            .sameObjectErr, .badIDErr, .pwdSameErr, .pwdTooShortErr, .pwdExpiredErr,
            .insideSharedErr, .insideTrashErr, .pwdNeedsChangeErr, .pwdPolicyErr,
            .alreadyLoggedInErr, .callNotAllowed, .cantMountMoreServers, .alreadyMounted, .sameNodeErr
        ]

        for code in allCodes {
            let rawValue = code.rawValue
            let recreated = AFPResultCode(rawValue: rawValue)
            #expect(recreated == code, "Failed round trip for \(code)")
        }
    }

    // MARK: - Pattern Matching Tests

    @Test("Pattern matching with AFPResultCode")
    func patternMatching() {
        let code: Int32 = -5018

        switch AFPResultCode(rawValue: code) {
        case .objectNotFound:
            // Expected
            break
        default:
            Issue.record("Should match objectNotFound")
        }
    }

    @Test("Unknown code returns nil")
    func unknownCodeReturnsNil() {
        let unknownCode = AFPResultCode(rawValue: -9999)
        #expect(unknownCode == nil)
    }

    // MARK: - Description Non-Empty Tests

    @Test("All result codes have non-empty descriptions")
    func allCodesHaveDescriptions() {
        let allCodes: [AFPResultCode] = [
            .noError, .accessDenied, .authContinue, .badUAM, .badVersNum,
            .bitmapErr, .cantMove, .denyConflict, .dirNotEmpty, .diskFull,
            .eofErr, .fileBusy, .flatVol, .itemNotFound, .lockErr,
            .miscErr, .noMoreLocks, .noServer, .objectExists, .objectNotFound,
            .paramErr, .rangeNotLocked, .rangeOverlap, .sessClsd, .userNotAuth,
            .callNotSupported, .objectTypeErr, .tooManyFilesOpen, .serverGoingDown,
            .cantRename, .dirNotFound, .iconTypeErr, .volLocked, .objectLocked,
            .containsSharedErr, .idNotFound, .idExists, .diffVolErr, .catalogChanged,
            .sameObjectErr, .badIDErr, .pwdSameErr, .pwdTooShortErr, .pwdExpiredErr,
            .insideSharedErr, .insideTrashErr, .pwdNeedsChangeErr, .pwdPolicyErr,
            .alreadyLoggedInErr, .callNotAllowed, .cantMountMoreServers, .alreadyMounted, .sameNodeErr
        ]

        for code in allCodes {
            #expect(!code.description.isEmpty, "Code \(code.rawValue) should have a description")
        }
    }

    // MARK: - CustomStringConvertible Tests

    @Test("CustomStringConvertible conformance")
    func customStringConvertibleConformance() {
        let code: any CustomStringConvertible = AFPResultCode.accessDenied
        #expect(!code.description.isEmpty)
    }
}

// MARK: - AFPError Extension for Convenience

extension AFPError {
    /// Convenience for testing - access denied error
    static var accessDenied: AFPError {
        .afpError(code: AFPResultCode.accessDenied.rawValue)
    }
}
