// SMBTypesTests.swift
// Tests
//
// Unit tests for SMBTypes - Type definitions for SMB2/3 server operations

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMBTypesTests {

    // MARK: - SMBFileHandle Tests

    @Test func fileHandleInit() {
        let handle = SMBFileHandle(
            id: 12345,
            isDirectory: false,
            afpForkRef: 100,
            afpDirectoryID: nil,
            volumeID: 1,
            path: "/path/to/file.txt"
        )
        #expect(handle.id == 12345)
        #expect(!handle.isDirectory)
        #expect(handle.afpForkRef == 100)
        #expect(handle.afpDirectoryID == nil)
        #expect(handle.volumeID == 1)
        #expect(handle.path == "/path/to/file.txt")
    }

    @Test func fileHandleDirectoryInit() {
        let handle = SMBFileHandle(
            id: 67890,
            isDirectory: true,
            afpForkRef: nil,
            afpDirectoryID: 500,
            volumeID: 2,
            path: "/path/to/folder"
        )
        #expect(handle.id == 67890)
        #expect(handle.isDirectory)
        #expect(handle.afpForkRef == nil)
        #expect(handle.afpDirectoryID == 500)
        #expect(handle.volumeID == 2)
    }

    @Test func fileHandleFileFactory() {
        let handle = SMBFileHandle.file(id: 111, forkRef: 222, volumeID: 3, path: "/test.txt")
        #expect(handle.id == 111)
        #expect(!handle.isDirectory)
        #expect(handle.afpForkRef == 222)
        #expect(handle.afpDirectoryID == nil)
        #expect(handle.volumeID == 3)
    }

    @Test func fileHandleDirectoryFactory() {
        let handle = SMBFileHandle.directory(id: 333, dirID: 444, volumeID: 4, path: "/folder")
        #expect(handle.id == 333)
        #expect(handle.isDirectory)
        #expect(handle.afpForkRef == nil)
        #expect(handle.afpDirectoryID == 444)
        #expect(handle.volumeID == 4)
    }

    @Test func fileHandleHashable() {
        let handle1 = SMBFileHandle(id: 1, isDirectory: false, volumeID: 1, path: "/a")
        let handle2 = SMBFileHandle(id: 1, isDirectory: false, volumeID: 1, path: "/a")
        let handle3 = SMBFileHandle(id: 2, isDirectory: false, volumeID: 1, path: "/b")

        #expect(handle1 == handle2)
        #expect(handle1 != handle3)

        var set = Set<SMBFileHandle>()
        set.insert(handle1)
        set.insert(handle2)  // Duplicate
        set.insert(handle3)
        #expect(set.count == 2)
    }

    @Test func fileHandleSendable() {
        let handle = SMBFileHandle(id: 1, isDirectory: false, volumeID: 1, path: "/test")
        Task {
            let _ = handle  // Use in async context
        }
    }

    // MARK: - SMBFileInfo Tests

    @Test func fileInfoInit() {
        let now = Date()
        let info = SMBFileInfo(
            name: "document.txt",
            isDirectory: false,
            size: 1024,
            creationTime: now,
            lastWriteTime: now
        )
        #expect(info.name == "document.txt")
        #expect(!info.isDirectory)
        #expect(info.size == 1024)
        #expect(info.allocationSize >= 1024)  // Rounded up to block size
        #expect(!info.attributes.contains(.directory))
    }

    @Test func fileInfoDirectoryInit() {
        let now = Date()
        let info = SMBFileInfo(
            name: "folder",
            isDirectory: true,
            size: 0,
            creationTime: now,
            lastWriteTime: now
        )
        #expect(info.name == "folder")
        #expect(info.isDirectory)
        #expect(info.attributes.contains(.directory))
    }

    @Test func fileInfoFullInit() {
        let creation = Date(timeIntervalSince1970: 1000000)
        let lastAccess = Date(timeIntervalSince1970: 2000000)
        let lastWrite = Date(timeIntervalSince1970: 3000000)
        let change = Date(timeIntervalSince1970: 4000000)

        let info = SMBFileInfo(
            name: "file.dat",
            isDirectory: false,
            size: 2048,
            allocationSize: 4096,
            creationTime: creation,
            lastAccessTime: lastAccess,
            lastWriteTime: lastWrite,
            changeTime: change,
            attributes: [.archive, .readOnly],
            fileId: 12345
        )

        #expect(info.name == "file.dat")
        #expect(info.size == 2048)
        #expect(info.allocationSize == 4096)
        #expect(info.creationTime == creation)
        #expect(info.lastAccessTime == lastAccess)
        #expect(info.lastWriteTime == lastWrite)
        #expect(info.changeTime == change)
        #expect(info.attributes.contains(.archive))
        #expect(info.attributes.contains(.readOnly))
        #expect(info.fileId == 12345)
    }

    @Test func fileInfoDefaultOptionals() {
        let now = Date()
        let info = SMBFileInfo(
            name: "test.txt",
            isDirectory: false,
            size: 512,
            creationTime: now,
            lastWriteTime: now
        )
        // Check defaults
        #expect(info.lastAccessTime == now)  // Defaults to lastWriteTime
        #expect(info.changeTime == now)      // Defaults to lastWriteTime
        #expect(info.allocationSize == 4096)  // Rounded to 4096 block
        #expect(info.fileId == 0)
    }

    @Test func fileInfoAllocationRounding() {
        let now = Date()
        // Size 0 should have allocation 0
        let info0 = SMBFileInfo(name: "empty", isDirectory: false, size: 0, creationTime: now, lastWriteTime: now)
        #expect(info0.allocationSize == 0)

        // Size 1 should round up to 4096
        let info1 = SMBFileInfo(name: "tiny", isDirectory: false, size: 1, creationTime: now, lastWriteTime: now)
        #expect(info1.allocationSize == 4096)

        // Size 4096 should stay 4096
        let info4096 = SMBFileInfo(name: "block", isDirectory: false, size: 4096, creationTime: now, lastWriteTime: now)
        #expect(info4096.allocationSize == 4096)

        // Size 4097 should round to 8192
        let info4097 = SMBFileInfo(name: "over", isDirectory: false, size: 4097, creationTime: now, lastWriteTime: now)
        #expect(info4097.allocationSize == 8192)
    }

    @Test func fileInfoSendable() {
        let now = Date()
        let info = SMBFileInfo(name: "test", isDirectory: false, size: 0, creationTime: now, lastWriteTime: now)
        Task {
            let _ = info
        }
    }

    // MARK: - SMBFileAttributes Tests

    @Test func fileAttributeValues() {
        #expect(SMBFileAttributes.readOnly.rawValue == 0x0001)
        #expect(SMBFileAttributes.hidden.rawValue == 0x0002)
        #expect(SMBFileAttributes.system.rawValue == 0x0004)
        #expect(SMBFileAttributes.directory.rawValue == 0x0010)
        #expect(SMBFileAttributes.archive.rawValue == 0x0020)
        #expect(SMBFileAttributes.normal.rawValue == 0x0080)
        #expect(SMBFileAttributes.temporary.rawValue == 0x0100)
        #expect(SMBFileAttributes.sparseFile.rawValue == 0x0200)
        #expect(SMBFileAttributes.reparsePoint.rawValue == 0x0400)
        #expect(SMBFileAttributes.compressed.rawValue == 0x0800)
        #expect(SMBFileAttributes.offline.rawValue == 0x1000)
        #expect(SMBFileAttributes.notContentIndexed.rawValue == 0x2000)
        #expect(SMBFileAttributes.encrypted.rawValue == 0x4000)
    }

    @Test func fileAttributeOptionSet() {
        let attrs: SMBFileAttributes = [.readOnly, .hidden, .archive]
        #expect(attrs.contains(.readOnly))
        #expect(attrs.contains(.hidden))
        #expect(attrs.contains(.archive))
        #expect(!attrs.contains(.directory))
        #expect(attrs.rawValue == 0x0023)
    }

    // MARK: - SMBAccessMask Tests

    @Test func accessMaskFileRightsValues() {
        #expect(SMBAccessMask.readData.rawValue == 0x0001)
        #expect(SMBAccessMask.writeData.rawValue == 0x0002)
        #expect(SMBAccessMask.appendData.rawValue == 0x0004)
        #expect(SMBAccessMask.readEA.rawValue == 0x0008)
        #expect(SMBAccessMask.writeEA.rawValue == 0x0010)
        #expect(SMBAccessMask.execute.rawValue == 0x0020)
        #expect(SMBAccessMask.deleteChild.rawValue == 0x0040)
        #expect(SMBAccessMask.readAttributes.rawValue == 0x0080)
        #expect(SMBAccessMask.writeAttributes.rawValue == 0x0100)
    }

    @Test func accessMaskStandardRightsValues() {
        #expect(SMBAccessMask.delete.rawValue == 0x00010000)
        #expect(SMBAccessMask.readControl.rawValue == 0x00020000)
        #expect(SMBAccessMask.writeDAC.rawValue == 0x00040000)
        #expect(SMBAccessMask.writeOwner.rawValue == 0x00080000)
        #expect(SMBAccessMask.synchronize.rawValue == 0x00100000)
    }

    @Test func accessMaskGenericRightsValues() {
        #expect(SMBAccessMask.genericAll.rawValue == 0x10000000)
        #expect(SMBAccessMask.genericExecute.rawValue == 0x20000000)
        #expect(SMBAccessMask.genericWrite.rawValue == 0x40000000)
        #expect(SMBAccessMask.genericRead.rawValue == 0x80000000)
    }

    @Test func accessMaskMaximumAllowedValue() {
        #expect(SMBAccessMask.maximumAllowed.rawValue == 0x02000000)
    }

    @Test func accessMaskHasReadAccess() {
        let readData: SMBAccessMask = [.readData]
        #expect(readData.hasReadAccess)

        let genericRead: SMBAccessMask = [.genericRead]
        #expect(genericRead.hasReadAccess)

        let genericAll: SMBAccessMask = [.genericAll]
        #expect(genericAll.hasReadAccess)

        let maximumAllowed: SMBAccessMask = [.maximumAllowed]
        #expect(maximumAllowed.hasReadAccess)

        let writeOnly: SMBAccessMask = [.writeData]
        #expect(!writeOnly.hasReadAccess)
    }

    @Test func accessMaskHasWriteAccess() {
        let writeData: SMBAccessMask = [.writeData]
        #expect(writeData.hasWriteAccess)

        let appendData: SMBAccessMask = [.appendData]
        #expect(appendData.hasWriteAccess)

        let genericWrite: SMBAccessMask = [.genericWrite]
        #expect(genericWrite.hasWriteAccess)

        let genericAll: SMBAccessMask = [.genericAll]
        #expect(genericAll.hasWriteAccess)

        let maximumAllowed: SMBAccessMask = [.maximumAllowed]
        #expect(maximumAllowed.hasWriteAccess)

        let readOnly: SMBAccessMask = [.readData]
        #expect(!readOnly.hasWriteAccess)
    }

    // MARK: - SMBCreateDisposition Tests

    @Test func createDispositionValues() {
        #expect(SMBCreateDisposition.supersede.rawValue == 0)
        #expect(SMBCreateDisposition.open.rawValue == 1)
        #expect(SMBCreateDisposition.create.rawValue == 2)
        #expect(SMBCreateDisposition.openIf.rawValue == 3)
        #expect(SMBCreateDisposition.overwrite.rawValue == 4)
        #expect(SMBCreateDisposition.overwriteIf.rawValue == 5)
    }

    // MARK: - SMBCreateOptions Tests

    @Test func createOptionsValues() {
        #expect(SMBCreateOptions.directoryFile.rawValue == 0x0001)
        #expect(SMBCreateOptions.writeThrough.rawValue == 0x0002)
        #expect(SMBCreateOptions.sequentialOnly.rawValue == 0x0004)
        #expect(SMBCreateOptions.noIntermediateBuffering.rawValue == 0x0008)
        #expect(SMBCreateOptions.nonDirectoryFile.rawValue == 0x0040)
        #expect(SMBCreateOptions.deleteOnClose.rawValue == 0x1000)
        #expect(SMBCreateOptions.openForBackupIntent.rawValue == 0x4000)
    }

    @Test func createOptionsOptionSet() {
        let opts: SMBCreateOptions = [.directoryFile, .writeThrough]
        #expect(opts.contains(.directoryFile))
        #expect(opts.contains(.writeThrough))
        #expect(!opts.contains(.nonDirectoryFile))
    }

    // MARK: - SMBCreateAction Tests

    @Test func createActionValues() {
        #expect(SMBCreateAction.superseded.rawValue == 0)
        #expect(SMBCreateAction.opened.rawValue == 1)
        #expect(SMBCreateAction.created.rawValue == 2)
        #expect(SMBCreateAction.overwritten.rawValue == 3)
    }

    // MARK: - SMBCreateResult Tests

    @Test func createResultInit() {
        let now = Date()
        let handle = SMBFileHandle.file(id: 1, forkRef: 2, volumeID: 3, path: "/test.txt")
        let info = SMBFileInfo(name: "test.txt", isDirectory: false, size: 100, creationTime: now, lastWriteTime: now)
        let result = SMBCreateResult(handle: handle, action: .created, info: info)

        #expect(result.handle.id == 1)
        #expect(result.action == .created)
        #expect(result.info.name == "test.txt")
    }

    @Test func createResultSendable() {
        let now = Date()
        let handle = SMBFileHandle.file(id: 1, forkRef: 2, volumeID: 3, path: "/test")
        let info = SMBFileInfo(name: "test", isDirectory: false, size: 0, creationTime: now, lastWriteTime: now)
        let result = SMBCreateResult(handle: handle, action: .opened, info: info)
        Task {
            let _ = result
        }
    }

    // MARK: - SMBShareType Tests

    @Test func shareTypeValues() {
        #expect(SMBShareType.disk.rawValue == 0x01)
        #expect(SMBShareType.pipe.rawValue == 0x02)
        #expect(SMBShareType.print.rawValue == 0x03)
    }

    // MARK: - SMBShareInfo Tests

    @Test func shareInfoDefaultInit() {
        let info = SMBShareInfo(name: "Documents")
        #expect(info.name == "Documents")
        #expect(info.type == .disk)
        #expect(info.remark == nil)
    }

    @Test func shareInfoFullInit() {
        let info = SMBShareInfo(name: "IPC$", type: .pipe, remark: "Remote IPC")
        #expect(info.name == "IPC$")
        #expect(info.type == .pipe)
        #expect(info.remark == "Remote IPC")
    }

    @Test func shareInfoSendable() {
        let info = SMBShareInfo(name: "Test")
        Task {
            let _ = info
        }
    }

    // MARK: - SMBFileInfoClass (SMBTypes version) Tests

    @Test func smbFileInfoClassValues() {
        #expect(SMBFileInfoClass.basicInformation.rawValue == 0x04)
        #expect(SMBFileInfoClass.standardInformation.rawValue == 0x05)
        #expect(SMBFileInfoClass.internalInformation.rawValue == 0x06)
        #expect(SMBFileInfoClass.eaInformation.rawValue == 0x07)
        #expect(SMBFileInfoClass.accessInformation.rawValue == 0x08)
        #expect(SMBFileInfoClass.nameInformation.rawValue == 0x09)
        #expect(SMBFileInfoClass.positionInformation.rawValue == 0x0E)
        #expect(SMBFileInfoClass.modeInformation.rawValue == 0x10)
        #expect(SMBFileInfoClass.alignmentInformation.rawValue == 0x11)
        #expect(SMBFileInfoClass.allInformation.rawValue == 0x12)
        #expect(SMBFileInfoClass.endOfFileInformation.rawValue == 0x14)
        #expect(SMBFileInfoClass.streamInformation.rawValue == 0x16)
        #expect(SMBFileInfoClass.networkOpenInformation.rawValue == 0x22)
        #expect(SMBFileInfoClass.attributeTagInformation.rawValue == 0x23)
        #expect(SMBFileInfoClass.idInformation.rawValue == 0x3B)
    }

    // MARK: - SMBFilesystemInfoClass Tests

    @Test func filesystemInfoClassValues() {
        #expect(SMBFilesystemInfoClass.volumeInformation.rawValue == 0x01)
        #expect(SMBFilesystemInfoClass.sizeInformation.rawValue == 0x03)
        #expect(SMBFilesystemInfoClass.deviceInformation.rawValue == 0x04)
        #expect(SMBFilesystemInfoClass.attributeInformation.rawValue == 0x05)
        #expect(SMBFilesystemInfoClass.fullSizeInformation.rawValue == 0x07)
        #expect(SMBFilesystemInfoClass.objectIdInformation.rawValue == 0x08)
        #expect(SMBFilesystemInfoClass.sectorSizeInformation.rawValue == 0x0B)
    }

    // MARK: - SMBDirectoryInfoClass (SMBTypes version) Tests

    @Test func smbDirectoryInfoClassValues() {
        #expect(SMBDirectoryInfoClass.directoryInformation.rawValue == 0x01)
        #expect(SMBDirectoryInfoClass.fullDirectoryInformation.rawValue == 0x02)
        #expect(SMBDirectoryInfoClass.bothDirectoryInformation.rawValue == 0x03)
        #expect(SMBDirectoryInfoClass.idBothDirectoryInformation.rawValue == 0x25)
        #expect(SMBDirectoryInfoClass.idFullDirectoryInformation.rawValue == 0x26)
    }

    // MARK: - SMBVolumeInfo Tests

    @Test func volumeInfoDefaultInit() {
        let info = SMBVolumeInfo()
        #expect(info.volumeSerialNumber == 0)
        #expect(info.volumeLabel == "")
        #expect(!info.supportsObjects)
    }

    @Test func volumeInfoFullInit() {
        let creation = Date(timeIntervalSince1970: 1000000)
        let info = SMBVolumeInfo(
            creationTime: creation,
            volumeSerialNumber: 0x12345678,
            volumeLabel: "MyVolume",
            supportsObjects: true
        )
        #expect(info.creationTime == creation)
        #expect(info.volumeSerialNumber == 0x12345678)
        #expect(info.volumeLabel == "MyVolume")
        #expect(info.supportsObjects)
    }

    @Test func volumeInfoSendable() {
        let info = SMBVolumeInfo()
        Task {
            let _ = info
        }
    }

    // MARK: - SMBFilesystemSizeInfo Tests

    @Test func filesystemSizeInfoInit() {
        let info = SMBFilesystemSizeInfo(
            totalAllocationUnits: 1000000,
            availableAllocationUnits: 500000
        )
        #expect(info.totalAllocationUnits == 1000000)
        #expect(info.availableAllocationUnits == 500000)
        #expect(info.sectorsPerAllocationUnit == 8)  // Default
        #expect(info.bytesPerSector == 512)  // Default
    }

    @Test func filesystemSizeInfoFullInit() {
        let info = SMBFilesystemSizeInfo(
            totalAllocationUnits: 2000000,
            availableAllocationUnits: 1000000,
            sectorsPerAllocationUnit: 16,
            bytesPerSector: 4096
        )
        #expect(info.totalAllocationUnits == 2000000)
        #expect(info.availableAllocationUnits == 1000000)
        #expect(info.sectorsPerAllocationUnit == 16)
        #expect(info.bytesPerSector == 4096)
    }

    @Test func filesystemSizeInfoTotalBytes() {
        let info = SMBFilesystemSizeInfo(
            totalAllocationUnits: 1000,
            availableAllocationUnits: 500,
            sectorsPerAllocationUnit: 8,
            bytesPerSector: 512
        )
        // totalBytes = 1000 * 8 * 512 = 4,096,000
        #expect(info.totalBytes == 4096000)
    }

    @Test func filesystemSizeInfoAvailableBytes() {
        let info = SMBFilesystemSizeInfo(
            totalAllocationUnits: 1000,
            availableAllocationUnits: 500,
            sectorsPerAllocationUnit: 8,
            bytesPerSector: 512
        )
        // availableBytes = 500 * 8 * 512 = 2,048,000
        #expect(info.availableBytes == 2048000)
    }

    @Test func filesystemSizeInfoSendable() {
        let info = SMBFilesystemSizeInfo(totalAllocationUnits: 1000, availableAllocationUnits: 500)
        Task {
            let _ = info
        }
    }

    // MARK: - SMBFilesystemAttributeInfo Tests

    @Test func filesystemAttributeInfoDefaultInit() {
        let info = SMBFilesystemAttributeInfo()
        #expect(info.attributes == 0x03)  // Default
        #expect(info.maximumComponentNameLength == 255)
        #expect(info.filesystemName == "NTFS")
    }

    @Test func filesystemAttributeInfoFullInit() {
        let info = SMBFilesystemAttributeInfo(
            attributes: 0x07,
            maximumComponentNameLength: 127,
            filesystemName: "CustomFS"
        )
        #expect(info.attributes == 0x07)
        #expect(info.maximumComponentNameLength == 127)
        #expect(info.filesystemName == "CustomFS")
    }

    @Test func filesystemAttributeInfoStandard() {
        let standard = SMBFilesystemAttributeInfo.standard
        #expect(standard.attributes == 0x03)
        #expect(standard.maximumComponentNameLength == 255)
        #expect(standard.filesystemName == "AfterTalk")
    }

    @Test func filesystemAttributeInfoSendable() {
        let info = SMBFilesystemAttributeInfo()
        Task {
            let _ = info
        }
    }

    // MARK: - OptionSet Sendable Tests

    @Test func fileAttributesSendable() {
        let attrs: SMBFileAttributes = [.readOnly, .archive]
        Task {
            let _ = attrs
        }
    }

    @Test func accessMaskSendable() {
        let mask: SMBAccessMask = [.readData, .writeData]
        Task {
            let _ = mask
        }
    }

    @Test func createOptionsSendable() {
        let opts: SMBCreateOptions = [.directoryFile]
        Task {
            let _ = opts
        }
    }

    // MARK: - Enum Sendable Tests

    @Test func createDispositionSendable() {
        let disposition = SMBCreateDisposition.create
        Task {
            let _ = disposition
        }
    }

    @Test func createActionSendable() {
        let action = SMBCreateAction.created
        Task {
            let _ = action
        }
    }

    @Test func shareTypeSendable() {
        let shareType = SMBShareType.disk
        Task {
            let _ = shareType
        }
    }

    @Test func fileInfoClassSendable() {
        let infoClass = SMBFileInfoClass.basicInformation
        Task {
            let _ = infoClass
        }
    }

    @Test func filesystemInfoClassSendable() {
        let infoClass = SMBFilesystemInfoClass.volumeInformation
        Task {
            let _ = infoClass
        }
    }

    @Test func directoryInfoClassSendable() {
        let infoClass = SMBDirectoryInfoClass.idBothDirectoryInformation
        Task {
            let _ = infoClass
        }
    }
}
