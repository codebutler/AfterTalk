// SMB2MessagesTests.swift
// Tests
//
// Unit tests for SMB2 message structures

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMB2MessagesTests {

    // MARK: - SMB2NegotiateRequest Tests

    @Test func negotiateRequestDefaultInit() {
        let request = SMB2NegotiateRequest()
        #expect(request.dialectCount == 0)
        #expect(request.securityMode.rawValue == 0)
        #expect(request.capabilities.rawValue == 0)
        #expect(request.dialects.isEmpty)
        #expect(SMB2NegotiateRequest.structureSize == 36)
    }

    @Test func negotiateRequestMutation() {
        var request = SMB2NegotiateRequest()
        request.dialectCount = 2
        request.securityMode = .signingEnabled
        request.capabilities = [.dfs, .leasing]
        request.dialects = [.smb202, .smb210]
        request.clientGuid = UUID()

        #expect(request.dialectCount == 2)
        #expect(request.securityMode.contains(.signingEnabled))
        #expect(request.capabilities.contains(.dfs))
        #expect(request.dialects.count == 2)
    }

    // MARK: - SMB2NegotiateResponse Tests

    @Test func negotiateResponseDefaultInit() {
        let response = SMB2NegotiateResponse()

        #expect(response.securityMode == .signingEnabled)
        #expect(response.dialectRevision == .smb210)
        #expect(response.maxTransactSize == 65536)
        #expect(response.maxReadSize == 65536)
        #expect(response.maxWriteSize == 65536)
        #expect(response.securityBuffer.isEmpty)
        #expect(SMB2NegotiateResponse.structureSize == 65)
    }

    @Test func negotiateResponseCustomInit() {
        let securityBuffer = Data([0x01, 0x02, 0x03])
        let response = SMB2NegotiateResponse(
            securityMode: [.signingEnabled, .signingRequired],
            dialectRevision: .smb300,
            serverGuid: UUID(),
            capabilities: [.dfs, .largeMTU],
            maxTransactSize: 1024 * 1024,
            maxReadSize: 1024 * 1024,
            maxWriteSize: 1024 * 1024,
            securityBuffer: securityBuffer
        )

        #expect(response.securityMode.contains(.signingRequired))
        #expect(response.dialectRevision == .smb300)
        #expect(response.capabilities.contains(.largeMTU))
        #expect(response.securityBuffer == securityBuffer)
    }

    @Test func negotiateResponseCurrentFileTime() {
        let time1 = SMB2NegotiateResponse.currentFileTime()
        // Small sleep to ensure time advances
        Thread.sleep(forTimeInterval: 0.001)
        let time2 = SMB2NegotiateResponse.currentFileTime()

        #expect(time1 > 0)
        #expect(time2 >= time1)
        // FILETIME should be reasonable (after year 2000 at least)
        // 2000-01-01 in FILETIME is approximately 125911584000000000
        #expect(time1 > 125911584000000000)
    }

    // MARK: - SMB2SessionSetupRequest Tests

    @Test func sessionSetupRequestDefaultInit() {
        let request = SMB2SessionSetupRequest()
        #expect(request.flags == 0)
        #expect(request.securityMode.rawValue == 0)
        #expect(request.capabilities.rawValue == 0)
        #expect(request.securityBufferOffset == 0)
        #expect(request.securityBufferLength == 0)
        #expect(request.securityBuffer.isEmpty)
        #expect(SMB2SessionSetupRequest.structureSize == 25)
    }

    // MARK: - SMB2SessionSetupResponse Tests

    @Test func sessionSetupResponseDefaultInit() {
        let response = SMB2SessionSetupResponse()
        #expect(response.sessionFlags == .isGuest)
        #expect(response.securityBuffer.isEmpty)
        #expect(SMB2SessionSetupResponse.structureSize == 9)
    }

    @Test func sessionSetupResponseCustomInit() {
        let buffer = Data([0xAA, 0xBB])
        let response = SMB2SessionSetupResponse(sessionFlags: .isNull, securityBuffer: buffer)
        #expect(response.sessionFlags == .isNull)
        #expect(response.securityBuffer == buffer)
    }

    // MARK: - SMB2LogoffRequest/Response Tests

    @Test func logoffRequestInit() {
        let request = SMB2LogoffRequest()
        #expect(request.reserved == 0)
        #expect(SMB2LogoffRequest.structureSize == 4)
    }

    @Test func logoffResponseInit() {
        let response = SMB2LogoffResponse()
        #expect(response.reserved == 0)
        #expect(SMB2LogoffResponse.structureSize == 4)
    }

    // MARK: - SMB2TreeConnectRequest Tests

    @Test func treeConnectRequestDefaultInit() {
        let request = SMB2TreeConnectRequest()
        #expect(request.flags == 0)
        #expect(request.pathOffset == 0)
        #expect(request.pathLength == 0)
        #expect(request.path == "")
        #expect(SMB2TreeConnectRequest.structureSize == 9)
    }

    // MARK: - SMB2TreeConnectResponse Tests

    @Test func treeConnectResponseDefaultInit() {
        let response = SMB2TreeConnectResponse()
        #expect(response.shareType == .disk)
        #expect(response.shareFlags.rawValue == 0)
        #expect(response.capabilities.rawValue == 0)
        #expect(response.maximalAccess == 0x001F01FF)
        #expect(SMB2TreeConnectResponse.structureSize == 16)
    }

    @Test func treeConnectResponseCustomInit() {
        let response = SMB2TreeConnectResponse(
            shareType: .pipe,
            shareFlags: [.noCaching],
            capabilities: [.dfs],
            maximalAccess: 0x00120089
        )
        #expect(response.shareType == .pipe)
        #expect(response.shareFlags.contains(.noCaching))
        #expect(response.capabilities.contains(.dfs))
    }

    // MARK: - SMB2TreeDisconnectRequest/Response Tests

    @Test func treeDisconnectRequestInit() {
        let request = SMB2TreeDisconnectRequest()
        #expect(request.reserved == 0)
        #expect(SMB2TreeDisconnectRequest.structureSize == 4)
    }

    @Test func treeDisconnectResponseInit() {
        let response = SMB2TreeDisconnectResponse()
        #expect(response.reserved == 0)
        #expect(SMB2TreeDisconnectResponse.structureSize == 4)
    }

    // MARK: - SMB2CreateRequest Tests

    @Test func createRequestDefaultInit() {
        let request = SMB2CreateRequest()
        #expect(request.securityFlags == 0)
        #expect(request.requestedOplockLevel == 0)
        #expect(request.impersonationLevel == 2)
        #expect(request.desiredAccess == 0)
        #expect(request.name == "")
        #expect(SMB2CreateRequest.structureSize == 57)
    }

    // MARK: - SMB2CreateResponse Tests

    @Test func createResponseDefaultInit() {
        let response = SMB2CreateResponse()
        #expect(response.oplockLevel == 0)
        #expect(response.flags == 0)
        #expect(response.createAction == 1)
        #expect(response.fileId.persistent == 0)
        #expect(SMB2CreateResponse.structureSize == 89)
    }

    @Test func createResponseCustomInit() {
        let fileId = SMB2FileId(persistent: 0x1234, volatile: 0x5678)
        let response = SMB2CreateResponse(
            createAction: 2,
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            allocationSize: 4096,
            endOfFile: 1024,
            fileAttributes: 0x80,
            fileId: fileId
        )
        #expect(response.createAction == 2)
        #expect(response.fileId.persistent == 0x1234)
        #expect(response.endOfFile == 1024)
    }

    // MARK: - SMB2CloseRequest Tests

    @Test func closeRequestDefaultInit() {
        let request = SMB2CloseRequest()
        #expect(request.flags == 0)
        #expect(request.fileId.persistent == 0)
        #expect(SMB2CloseRequest.structureSize == 24)
    }

    @Test func closeRequestCustomInit() {
        let fileId = SMB2FileId(persistent: 0xAAAA, volatile: 0xBBBB)
        let request = SMB2CloseRequest(fileId: fileId)
        #expect(request.fileId.persistent == 0xAAAA)
    }

    // MARK: - SMB2CloseResponse Tests

    @Test func closeResponseInit() {
        let response = SMB2CloseResponse()
        #expect(response.flags == 0)
        #expect(response.creationTime == 0)
        #expect(response.fileAttributes == 0)
        #expect(SMB2CloseResponse.structureSize == 60)
    }

    // MARK: - SMB2ReadRequest Tests

    @Test func readRequestDefaultInit() {
        let request = SMB2ReadRequest()
        #expect(request.length == 0)
        #expect(request.offset == 0)
        #expect(SMB2ReadRequest.structureSize == 49)
    }

    @Test func readRequestCustomInit() {
        let fileId = SMB2FileId(persistent: 0x1111, volatile: 0x2222)
        let request = SMB2ReadRequest(fileId: fileId, offset: 1024, length: 4096)
        #expect(request.fileId.persistent == 0x1111)
        #expect(request.offset == 1024)
        #expect(request.length == 4096)
    }

    // MARK: - SMB2ReadResponse Tests

    @Test func readResponseDefaultInit() {
        let response = SMB2ReadResponse()
        #expect(response.dataLength == 0)
        #expect(response.data.isEmpty)
        #expect(SMB2ReadResponse.structureSize == 17)
    }

    @Test func readResponseCustomInit() {
        let testData = Data([0x01, 0x02, 0x03, 0x04])
        let response = SMB2ReadResponse(data: testData)
        #expect(response.data == testData)
        #expect(response.dataLength == 4)
    }

    // MARK: - SMB2WriteRequest Tests

    @Test func writeRequestDefaultInit() {
        let request = SMB2WriteRequest()
        #expect(request.length == 0)
        #expect(request.offset == 0)
        #expect(request.data.isEmpty)
        #expect(SMB2WriteRequest.structureSize == 49)
    }

    @Test func writeRequestCustomInit() {
        let fileId = SMB2FileId(persistent: 0x3333, volatile: 0x4444)
        let testData = Data([0xAA, 0xBB, 0xCC])
        let request = SMB2WriteRequest(fileId: fileId, offset: 512, data: testData)
        #expect(request.fileId.persistent == 0x3333)
        #expect(request.offset == 512)
        #expect(request.data == testData)
        #expect(request.length == 3)
    }

    // MARK: - SMB2WriteResponse Tests

    @Test func writeResponseDefaultInit() {
        let response = SMB2WriteResponse()
        #expect(response.count == 0)
        #expect(response.remaining == 0)
        #expect(SMB2WriteResponse.structureSize == 17)
    }

    @Test func writeResponseCustomInit() {
        let response = SMB2WriteResponse(count: 1024)
        #expect(response.count == 1024)
    }

    // MARK: - SMB2FlushRequest/Response Tests

    @Test func flushRequestDefaultInit() {
        let request = SMB2FlushRequest()
        #expect(request.fileId.persistent == 0)
        #expect(SMB2FlushRequest.structureSize == 24)
    }

    @Test func flushRequestCustomInit() {
        let fileId = SMB2FileId(persistent: 0x5555, volatile: 0x6666)
        let request = SMB2FlushRequest(fileId: fileId)
        #expect(request.fileId.persistent == 0x5555)
    }

    @Test func flushResponseInit() {
        let response = SMB2FlushResponse()
        #expect(response.reserved == 0)
        #expect(SMB2FlushResponse.structureSize == 4)
    }

    // MARK: - SMB2LockElement Tests

    @Test func lockElementDefaultInit() {
        let element = SMB2LockElement()
        #expect(element.offset == 0)
        #expect(element.length == 0)
        #expect(element.flags.rawValue == 0)
        #expect(element.reserved == 0)
    }

    @Test func lockElementCustomInit() {
        let element = SMB2LockElement(
            offset: 1024,
            length: 4096,
            flags: [.exclusiveLock, .failImmediately],
            reserved: 0
        )
        #expect(element.offset == 1024)
        #expect(element.length == 4096)
        #expect(element.flags.contains(.exclusiveLock))
        #expect(element.flags.contains(.failImmediately))
    }

    // MARK: - SMB2LockFlags Tests

    @Test func lockFlagsValues() {
        #expect(SMB2LockFlags.sharedLock.rawValue == 0x00000001)
        #expect(SMB2LockFlags.exclusiveLock.rawValue == 0x00000002)
        #expect(SMB2LockFlags.unlock.rawValue == 0x00000004)
        #expect(SMB2LockFlags.failImmediately.rawValue == 0x00000010)
    }

    // MARK: - SMB2LockRequest Tests

    @Test func lockRequestDefaultInit() {
        let request = SMB2LockRequest()
        #expect(request.lockCount == 0)
        #expect(request.lockSequence == 0)
        #expect(request.locks.isEmpty)
        #expect(SMB2LockRequest.structureSize == 48)
    }

    @Test func lockRequestCustomInit() {
        let fileId = SMB2FileId(persistent: 0x7777, volatile: 0x8888)
        let locks = [SMB2LockElement(offset: 0, length: 100, flags: .sharedLock)]
        let request = SMB2LockRequest(lockCount: 1, lockSequence: 123, fileId: fileId, locks: locks)
        #expect(request.lockCount == 1)
        #expect(request.lockSequence == 123)
        #expect(request.locks.count == 1)
    }

    // MARK: - SMB2LockResponse Tests

    @Test func lockResponseInit() {
        let response = SMB2LockResponse()
        #expect(response.reserved == 0)
        #expect(SMB2LockResponse.structureSize == 4)
    }

    // MARK: - SMB2EchoRequest/Response Tests

    @Test func echoRequestInit() {
        let request = SMB2EchoRequest()
        #expect(request.reserved == 0)
        #expect(SMB2EchoRequest.structureSize == 4)
    }

    @Test func echoResponseInit() {
        let response = SMB2EchoResponse()
        #expect(response.reserved == 0)
        #expect(SMB2EchoResponse.structureSize == 4)
    }

    // MARK: - SMB2CancelRequest Tests

    @Test func cancelRequestInit() {
        let request = SMB2CancelRequest()
        #expect(request.reserved == 0)
        #expect(SMB2CancelRequest.structureSize == 4)
    }

    // MARK: - SMB2QueryDirectoryRequest Tests

    @Test func queryDirectoryRequestDefaultInit() {
        let request = SMB2QueryDirectoryRequest()
        #expect(request.fileInformationClass == 0)
        #expect(request.flags == 0)
        #expect(request.fileIndex == 0)
        #expect(request.fileName == "")
        #expect(SMB2QueryDirectoryRequest.structureSize == 33)
    }

    // MARK: - SMB2QueryDirectoryResponse Tests

    @Test func queryDirectoryResponseDefaultInit() {
        let response = SMB2QueryDirectoryResponse()
        #expect(response.outputBuffer.isEmpty)
        #expect(response.outputBufferLength == 0)
        #expect(SMB2QueryDirectoryResponse.structureSize == 9)
    }

    @Test func queryDirectoryResponseCustomInit() {
        let buffer = Data([0x01, 0x02, 0x03])
        let response = SMB2QueryDirectoryResponse(outputBuffer: buffer)
        #expect(response.outputBuffer == buffer)
        #expect(response.outputBufferLength == 3)
    }

    // MARK: - SMB2QueryInfoRequest Tests

    @Test func queryInfoRequestDefaultInit() {
        let request = SMB2QueryInfoRequest()
        #expect(request.infoType == 0)
        #expect(request.fileInfoClass == 0)
        #expect(request.outputBufferLength == 0)
        #expect(SMB2QueryInfoRequest.structureSize == 41)
    }

    // MARK: - SMB2QueryInfoResponse Tests

    @Test func queryInfoResponseDefaultInit() {
        let response = SMB2QueryInfoResponse()
        #expect(response.outputBuffer.isEmpty)
        #expect(SMB2QueryInfoResponse.structureSize == 9)
    }

    @Test func queryInfoResponseCustomInit() {
        let buffer = Data([0xAA, 0xBB])
        let response = SMB2QueryInfoResponse(outputBuffer: buffer)
        #expect(response.outputBuffer == buffer)
        #expect(response.outputBufferLength == 2)
    }

    // MARK: - SMB2SetInfoRequest Tests

    @Test func setInfoRequestDefaultInit() {
        let request = SMB2SetInfoRequest()
        #expect(request.infoType == 0)
        #expect(request.fileInfoClass == 0)
        #expect(request.buffer.isEmpty)
        #expect(SMB2SetInfoRequest.structureSize == 33)
    }

    // MARK: - SMB2SetInfoResponse Tests

    @Test func setInfoResponseInit() {
        let response = SMB2SetInfoResponse()
        #expect(SMB2SetInfoResponse.structureSize == 2)
        _ = response  // Use response
    }

    // MARK: - SMB2OplockLevel Tests

    @Test func oplockLevelValues() {
        #expect(SMB2OplockLevel.none.rawValue == 0x00)
        #expect(SMB2OplockLevel.levelII.rawValue == 0x01)
        #expect(SMB2OplockLevel.exclusive.rawValue == 0x08)
        #expect(SMB2OplockLevel.batch.rawValue == 0x09)
        #expect(SMB2OplockLevel.lease.rawValue == 0xFF)
    }

    // MARK: - SMB2OplockBreak Tests

    @Test func oplockBreakDefaultInit() {
        let oplock = SMB2OplockBreak()
        #expect(oplock.oplockLevel == 0)
        #expect(oplock.reserved == 0)
        #expect(oplock.reserved2 == 0)
        #expect(SMB2OplockBreak.structureSize == 24)
    }

    @Test func oplockBreakCustomInit() {
        let fileId = SMB2FileId(persistent: 0xAAAA, volatile: 0xBBBB)
        let oplock = SMB2OplockBreak(oplockLevel: 0x01, fileId: fileId)
        #expect(oplock.oplockLevel == 0x01)
        #expect(oplock.fileId.persistent == 0xAAAA)
    }

    @Test func oplockBreakEnumInit() {
        let fileId = SMB2FileId(persistent: 0x1111, volatile: 0x2222)
        let oplock = SMB2OplockBreak(oplockLevel: .levelII, fileId: fileId)
        #expect(oplock.oplockLevel == SMB2OplockLevel.levelII.rawValue)
    }

    // MARK: - SMB2ErrorResponse Tests

    @Test func errorResponseInit() {
        let response = SMB2ErrorResponse()
        #expect(response.errorContextCount == 0)
        #expect(response.reserved == 0)
        #expect(response.byteCount == 0)
        #expect(response.errorData.isEmpty)
        #expect(SMB2ErrorResponse.structureSize == 9)
    }

    // MARK: - SMB2InfoType Tests

    @Test func infoTypeValues() {
        #expect(SMB2InfoType.file.rawValue == 0x01)
        #expect(SMB2InfoType.filesystem.rawValue == 0x02)
        #expect(SMB2InfoType.security.rawValue == 0x03)
        #expect(SMB2InfoType.quota.rawValue == 0x04)
    }

    // MARK: - SMB2FileInfoClass Tests

    @Test func fileInfoClassValues() {
        #expect(SMB2FileInfoClass.basicInformation.rawValue == 0x04)
        #expect(SMB2FileInfoClass.standardInformation.rawValue == 0x05)
        #expect(SMB2FileInfoClass.internalInformation.rawValue == 0x06)
        #expect(SMB2FileInfoClass.eaInformation.rawValue == 0x07)
        #expect(SMB2FileInfoClass.accessInformation.rawValue == 0x08)
        #expect(SMB2FileInfoClass.nameInformation.rawValue == 0x09)
        #expect(SMB2FileInfoClass.renameInformation.rawValue == 0x0A)
        #expect(SMB2FileInfoClass.dispositionInformation.rawValue == 0x0D)
        #expect(SMB2FileInfoClass.positionInformation.rawValue == 0x0E)
        #expect(SMB2FileInfoClass.fullEaInformation.rawValue == 0x0F)
        #expect(SMB2FileInfoClass.modeInformation.rawValue == 0x10)
        #expect(SMB2FileInfoClass.alignmentInformation.rawValue == 0x11)
        #expect(SMB2FileInfoClass.allInformation.rawValue == 0x12)
        #expect(SMB2FileInfoClass.allocationInformation.rawValue == 0x13)
        #expect(SMB2FileInfoClass.endOfFileInformation.rawValue == 0x14)
        #expect(SMB2FileInfoClass.streamInformation.rawValue == 0x16)
        #expect(SMB2FileInfoClass.compressionInformation.rawValue == 0x1C)
        #expect(SMB2FileInfoClass.networkOpenInformation.rawValue == 0x22)
        #expect(SMB2FileInfoClass.attributeTagInformation.rawValue == 0x23)
        #expect(SMB2FileInfoClass.idBothDirectoryInformation.rawValue == 0x25)
        #expect(SMB2FileInfoClass.idFullDirectoryInformation.rawValue == 0x26)
        #expect(SMB2FileInfoClass.normalizedNameInformation.rawValue == 0x30)
        #expect(SMB2FileInfoClass.idInformation.rawValue == 0x3B)
    }

    // MARK: - SMB2FSInfoClass Tests

    @Test func fsInfoClassValues() {
        #expect(SMB2FSInfoClass.volumeInformation.rawValue == 0x01)
        #expect(SMB2FSInfoClass.labelInformation.rawValue == 0x02)
        #expect(SMB2FSInfoClass.sizeInformation.rawValue == 0x03)
        #expect(SMB2FSInfoClass.deviceInformation.rawValue == 0x04)
        #expect(SMB2FSInfoClass.attributeInformation.rawValue == 0x05)
        #expect(SMB2FSInfoClass.controlInformation.rawValue == 0x06)
        #expect(SMB2FSInfoClass.fullSizeInformation.rawValue == 0x07)
        #expect(SMB2FSInfoClass.objectIdInformation.rawValue == 0x08)
        #expect(SMB2FSInfoClass.driverPathInformation.rawValue == 0x09)
        #expect(SMB2FSInfoClass.sectorSizeInformation.rawValue == 0x0B)
    }

    // MARK: - SMB2DirectoryInfoClass Tests

    @Test func directoryInfoClassValues() {
        #expect(SMB2DirectoryInfoClass.directoryInformation.rawValue == 0x01)
        #expect(SMB2DirectoryInfoClass.fullDirectoryInformation.rawValue == 0x02)
        #expect(SMB2DirectoryInfoClass.bothDirectoryInformation.rawValue == 0x03)
        #expect(SMB2DirectoryInfoClass.namesInformation.rawValue == 0x0C)
        #expect(SMB2DirectoryInfoClass.idBothDirectoryInformation.rawValue == 0x25)
        #expect(SMB2DirectoryInfoClass.idFullDirectoryInformation.rawValue == 0x26)
    }

    // MARK: - SMB2CreateDisposition Tests

    @Test func createDispositionValues() {
        #expect(SMB2CreateDisposition.supersede.rawValue == 0)
        #expect(SMB2CreateDisposition.open.rawValue == 1)
        #expect(SMB2CreateDisposition.create.rawValue == 2)
        #expect(SMB2CreateDisposition.openIf.rawValue == 3)
        #expect(SMB2CreateDisposition.overwrite.rawValue == 4)
        #expect(SMB2CreateDisposition.overwriteIf.rawValue == 5)
    }

    // MARK: - SMB2CreateAction Tests

    @Test func createActionValues() {
        #expect(SMB2CreateAction.superseded.rawValue == 0)
        #expect(SMB2CreateAction.opened.rawValue == 1)
        #expect(SMB2CreateAction.created.rawValue == 2)
        #expect(SMB2CreateAction.overwritten.rawValue == 3)
    }

    // MARK: - SMB2IoctlRequest Tests

    @Test func ioctlRequestDefaultInit() {
        let request = SMB2IoctlRequest()
        #expect(request.ctlCode == 0)
        #expect(request.inputBuffer.isEmpty)
        #expect(SMB2IoctlRequest.structureSize == 57)
    }

    // MARK: - SMB2IoctlResponse Tests

    @Test func ioctlResponseDefaultInit() {
        let response = SMB2IoctlResponse()
        #expect(response.ctlCode == 0)
        #expect(response.outputBuffer.isEmpty)
        #expect(SMB2IoctlResponse.structureSize == 49)
    }

    @Test func ioctlResponseCustomInit() {
        let fileId = SMB2FileId(persistent: 0x1111, volatile: 0x2222)
        let buffer = Data([0x01, 0x02])
        let response = SMB2IoctlResponse(ctlCode: 0x0011C017, fileId: fileId, outputBuffer: buffer)
        #expect(response.ctlCode == 0x0011C017)
        #expect(response.fileId.persistent == 0x1111)
        #expect(response.outputBuffer == buffer)
    }

    // MARK: - SMB2CtlCode Tests

    @Test func ctlCodeValues() {
        #expect(SMB2CtlCode.fsctlDfsGetReferrals.rawValue == 0x00060194)
        #expect(SMB2CtlCode.fsctlPipeTransceive.rawValue == 0x0011C017)
        #expect(SMB2CtlCode.fsctlPipeWait.rawValue == 0x00110018)
        #expect(SMB2CtlCode.fsctlValidateNegotiateInfo.rawValue == 0x00140204)
        #expect(SMB2CtlCode.fsctlQueryNetworkInterfaceInfo.rawValue == 0x001401FC)
        #expect(SMB2CtlCode.fsctlFileLevelTrim.rawValue == 0x00098208)
        #expect(SMB2CtlCode.fsctlCreateOrGetObjectId.rawValue == 0x000900C0)
    }

    // MARK: - SMB2QueryDirectoryFlags Tests

    @Test func queryDirectoryFlagsValues() {
        #expect(SMB2QueryDirectoryFlags.restartScans.rawValue == 0x01)
        #expect(SMB2QueryDirectoryFlags.returnSingleEntry.rawValue == 0x02)
        #expect(SMB2QueryDirectoryFlags.indexSpecified.rawValue == 0x04)
        #expect(SMB2QueryDirectoryFlags.reopen.rawValue == 0x10)
    }

    // MARK: - SMB2CreateContext Tests

    @Test func createContextDefaultInit() {
        let context = SMB2CreateContext()
        #expect(context.next == 0)
        #expect(context.nameOffset == 0)
        #expect(context.nameLength == 0)
        #expect(context.name == "")
        #expect(context.data.isEmpty)
    }

    @Test func createContextCustomInit() {
        let data = Data([0x01, 0x02, 0x03])
        let context = SMB2CreateContext(name: "AAPL", data: data)
        #expect(context.name == "AAPL")
        #expect(context.data == data)
    }

    // MARK: - AAPL Extension Tests

    @Test func aaplCreateTagValue() {
        #expect(SMB2_CREATE_TAG_AAPL == "AAPL")
    }

    @Test func aaplCommandValues() {
        #expect(AAPLCommand.serverQuery.rawValue == 1)
        #expect(AAPLCommand.resolveId.rawValue == 2)
    }

    @Test func aaplRequestBitmapValues() {
        #expect(AAPLRequestBitmap.serverCaps.rawValue == 1)
        #expect(AAPLRequestBitmap.volumeCaps.rawValue == 2)
        #expect(AAPLRequestBitmap.modelInfo.rawValue == 4)
    }

    @Test func aaplServerCapsValues() {
        #expect(AAPLServerCaps.supportsReadDirAttr.rawValue == 1)
        #expect(AAPLServerCaps.supportsOSXCopyfile.rawValue == 2)
        #expect(AAPLServerCaps.unixBased.rawValue == 4)
        #expect(AAPLServerCaps.supportsNFSACE.rawValue == 8)
    }

    @Test func aaplVolumeCapsValues() {
        #expect(AAPLVolumeCaps.supportsResolveID.rawValue == 1)
        #expect(AAPLVolumeCaps.caseSensitive.rawValue == 2)
        #expect(AAPLVolumeCaps.fullSync.rawValue == 4)
    }

    @Test func aaplServerQueryRequestDefaultInit() {
        let request = AAPLServerQueryRequest()
        #expect(request.command == AAPLCommand.serverQuery.rawValue)
        #expect(request.reserved == 0)
        #expect(request.requestBitmap.rawValue == 0)
        #expect(request.clientCapabilities.rawValue == 0)
    }

    @Test func aaplServerQueryRequestCustomInit() {
        let request = AAPLServerQueryRequest(
            requestBitmap: [.serverCaps, .modelInfo],
            clientCapabilities: [.supportsReadDirAttr]
        )
        #expect(request.requestBitmap.contains(.serverCaps))
        #expect(request.requestBitmap.contains(.modelInfo))
        #expect(request.clientCapabilities.contains(.supportsReadDirAttr))
    }

    @Test func aaplServerQueryResponseDefaultInit() {
        let response = AAPLServerQueryResponse()
        #expect(response.command == AAPLCommand.serverQuery.rawValue)
        #expect(response.reserved == 0)
        #expect(response.replyBitmap.rawValue == 0)
        #expect(response.serverCapabilities == nil)
        #expect(response.volumeCapabilities == nil)
        #expect(response.modelString == nil)
    }

    @Test func aaplServerQueryResponseCustomInit() {
        let response = AAPLServerQueryResponse(
            replyBitmap: [.serverCaps, .volumeCaps, .modelInfo],
            serverCapabilities: [.unixBased],
            volumeCapabilities: [.caseSensitive],
            modelString: "MacBookPro"
        )
        #expect(response.replyBitmap.contains(.serverCaps))
        #expect(response.serverCapabilities?.contains(.unixBased) == true)
        #expect(response.volumeCapabilities?.contains(.caseSensitive) == true)
        #expect(response.modelString == "MacBookPro")
    }

    // MARK: - SMB2ChangeNotifyRequest Tests

    @Test func changeNotifyRequestDefaultInit() {
        let request = SMB2ChangeNotifyRequest()
        #expect(request.flags.rawValue == 0)
        #expect(request.outputBufferLength == 0)
        #expect(request.completionFilter.rawValue == 0)
        #expect(SMB2ChangeNotifyRequest.structureSize == 32)
    }

    @Test func changeNotifyRequestCustomInit() {
        let fileId = SMB2FileId(persistent: 0x1234, volatile: 0x5678)
        let request = SMB2ChangeNotifyRequest(
            flags: .watchTree,
            outputBufferLength: 65536,
            fileId: fileId,
            completionFilter: [.fileName, .size]
        )
        #expect(request.flags.contains(.watchTree))
        #expect(request.outputBufferLength == 65536)
        #expect(request.completionFilter.contains(.fileName))
        #expect(request.completionFilter.contains(.size))
    }

    // MARK: - SMB2ChangeNotifyResponse Tests

    @Test func changeNotifyResponseDefaultInit() {
        let response = SMB2ChangeNotifyResponse()
        #expect(response.outputBuffer.isEmpty)
        #expect(response.outputBufferLength == 0)
        #expect(SMB2ChangeNotifyResponse.structureSize == 9)
    }

    @Test func changeNotifyResponseCustomInit() {
        let buffer = Data([0x01, 0x02, 0x03, 0x04])
        let response = SMB2ChangeNotifyResponse(outputBuffer: buffer)
        #expect(response.outputBuffer == buffer)
        #expect(response.outputBufferLength == 4)
    }

    // MARK: - SMB2ChangeNotifyFlags Tests

    @Test func changeNotifyFlagsValues() {
        #expect(SMB2ChangeNotifyFlags.watchTree.rawValue == 0x0001)
    }

    // MARK: - SMB2CompletionFilter Tests

    @Test func completionFilterValues() {
        #expect(SMB2CompletionFilter.fileName.rawValue == 0x00000001)
        #expect(SMB2CompletionFilter.dirName.rawValue == 0x00000002)
        #expect(SMB2CompletionFilter.attributes.rawValue == 0x00000004)
        #expect(SMB2CompletionFilter.size.rawValue == 0x00000008)
        #expect(SMB2CompletionFilter.lastWrite.rawValue == 0x00000010)
        #expect(SMB2CompletionFilter.lastAccess.rawValue == 0x00000020)
        #expect(SMB2CompletionFilter.creation.rawValue == 0x00000040)
        #expect(SMB2CompletionFilter.ea.rawValue == 0x00000080)
        #expect(SMB2CompletionFilter.security.rawValue == 0x00000100)
        #expect(SMB2CompletionFilter.streamName.rawValue == 0x00000200)
        #expect(SMB2CompletionFilter.streamSize.rawValue == 0x00000400)
        #expect(SMB2CompletionFilter.streamWrite.rawValue == 0x00000800)
    }

    // MARK: - FileNotifyAction Tests

    @Test func fileNotifyActionValues() {
        #expect(FileNotifyAction.added.rawValue == 0x00000001)
        #expect(FileNotifyAction.removed.rawValue == 0x00000002)
        #expect(FileNotifyAction.modified.rawValue == 0x00000003)
        #expect(FileNotifyAction.renamedOldName.rawValue == 0x00000004)
        #expect(FileNotifyAction.renamedNewName.rawValue == 0x00000005)
        #expect(FileNotifyAction.addedStream.rawValue == 0x00000006)
        #expect(FileNotifyAction.removedStream.rawValue == 0x00000007)
        #expect(FileNotifyAction.modifiedStream.rawValue == 0x00000008)
        #expect(FileNotifyAction.removedByDelete.rawValue == 0x00000009)
        #expect(FileNotifyAction.idNotTunnelled.rawValue == 0x0000000A)
        #expect(FileNotifyAction.tunnelledIdCollision.rawValue == 0x0000000B)
    }

    // MARK: - FileNotifyInformation Tests

    @Test func fileNotifyInformationDefaultInit() {
        let info = FileNotifyInformation(action: .added, fileName: "test.txt")
        #expect(info.nextEntryOffset == 0)
        #expect(info.action == .added)
        #expect(info.fileName == "test.txt")
    }

    @Test func fileNotifyInformationCustomInit() {
        let info = FileNotifyInformation(
            nextEntryOffset: 48,
            action: .modified,
            fileName: "document.doc"
        )
        #expect(info.nextEntryOffset == 48)
        #expect(info.action == .modified)
        #expect(info.fileName == "document.doc")
    }
}
