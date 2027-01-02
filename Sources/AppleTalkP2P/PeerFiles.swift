// PeerFiles.swift
// AppleTalkP2P
//
// Files that two linked computers send each other (docs/P2P_PROTOCOL.md section 11.9).

public import AfterTalkChat
public import Foundation

/// What the two computers of a file say to each other, on their direct link.
public enum PeerFileMessage: Codable, Equatable, Sendable {
    /// The recipient asks for a piece. Sent again from where it was after a lost connection.
    case get(LobbyStamp, at: Int64, count: Int)
    case piece(LobbyStamp, at: Int64, Data)
    /// The recipient has all of it.
    case arrived(LobbyStamp)
    /// From either side. Nothing more comes.
    case ended(LobbyStamp, LobbyTransfer.Reason)
}

#if !os(WASI)

import Crypto
import Logging
import ClassicMacFormats
import Utilities

private let logger = Logger(label: "com.codebutler.aftertalk.files")

/// Why a file can't be offered.
public enum PeerFileError: LocalizedError, Equatable {
    case notAFile(String)
    case tooLarge(String)
    case unreadable(String)
    case noSuchFile

    public var errorDescription: String? {
        switch self {
        case .notAFile(let name): "\"\(name)\" is not a file. Folders can't be sent, but archives of them can."
        case .tooLarge(let name): "\"\(name)\" is too large to send."
        case .unreadable(let name): "\"\(name)\" can't be read."
        case .noSuchFile: "There is no such file in the messages."
        }
    }
}

/// Sends the files that the user offered, and saves those that the user accepted. Nothing comes before the user asked
/// for it, and only from trusted peers.
///
/// The recipient pulls: it says which piece it wants next, so it is never sent more than it can write, and a transfer
/// goes on after a lost connection or a restart from the bytes that are there.
public actor PeerFiles {
    /// In Base64 inside JSON it is still far below the largest message of a data channel.
    static let pieceSize = 48 * 1_024
    /// Pieces that are asked for before the first of them has come, so that a long way doesn't slow the transfer down.
    static let window = 8
    /// Files that come from one peer at the same time. The others wait for their turn. All pieces that are asked for
    /// can wait at the sender at once, and must stay far below
    /// ``WebRTCDataChannelTransport/maxUnsentControlBytes``, where it ends the connection.
    static let maxFiles = 4

    /// A file that comes.
    private struct Incoming {
        let file: LobbyFile
        let handle: FileHandle
        let link: UUID
        var received: Int64
        var requested: Int64
        /// Whether ``advance(_:)`` is asking for pieces. Only one at a time, or its requests could pass each other on the
        /// way and the pieces would come in the wrong order.
        var isAsking = false
    }

    /// A file that goes.
    private struct Outgoing {
        let handle: FileHandle
        let resourceFork: Data
        let link: UUID
    }

    /// A linked peer that files can go to and come from.
    private struct Link {
        let node: Data
        /// Whether the peer knows who this computer is, and so answers requests.
        var isReady = false
        let send: @Sendable (PeerFileMessage) async throws -> Void
    }

    private let mail: LobbyMail
    private var links: [UUID: Link] = [:]
    private var incoming: [LobbyStamp: Incoming] = [:]
    /// Files that will be in ``incoming`` once their part on this computer is open, and the link that they come from.
    private var beginning: [LobbyStamp: UUID] = [:]
    /// Files that are complete and being checked. They still count as accepted.
    private var finishing: Set<LobbyStamp> = []
    private var outgoing: [LobbyStamp: Outgoing] = [:]
    /// Pieces that were asked for while the file is opened and compared with the offer.
    private var opening: [LobbyStamp: (link: UUID, requests: [(offset: Int64, count: Int)])] = [:]

    init(mail: LobbyMail) { self.mail = mail }

    // MARK: - For the user

    /// Where files go unless the user says something else.
    public static var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    /// Offers a file to a trusted peer. It is read again when the other one wants it.
    func offer(
        _ url: URL, to person: LobbyPerson, at node: Data, named nodeName: String, as sender: LobbyPerson
    ) async throws -> LobbyMessageToOne {
        let file = try await Self.onQueue { try Self.describe(url) }
        return try await mail.send(
            file.name, to: person, at: node, named: nodeName, as: sender, file: file, path: url.standardizedFileURL.path
        )
    }

    /// Takes a file that was offered, now or as soon as the two computers are connected.
    ///
    /// - Parameter folder: Where it goes. Nothing that is there is replaced.
    public func accept(_ id: LobbyStamp, into folder: URL) async throws {
        guard let message = await mail.message(id), !message.isOwn, let file = message.file else { throw PeerFileError.noSuchFile }
        guard message.transfer?.step == .offered || message.transfer?.step == .ended else { return }
        let path = try await Self.onQueue { try Self.createPartialFile(for: file, in: folder).path }
        // Only the first of two clicks counts.
        guard await mail.message(id)?.transfer == message.transfer else {
            try? FileManager.default.removeItem(atPath: path)
            return
        }
        await mail.setTransfer(LobbyTransfer(.accepted, path: path), of: id)
        if let link = links.first(where: { $0.value.node == message.correspondent.node && $0.value.isReady })?.key {
            await begin(id, on: link)
        }
    }

    /// Declines a file, stops one that is on its way, or takes back what was offered.
    public func stop(_ id: LobbyStamp) async {
        guard let message = await mail.message(id), message.file != nil, let transfer = message.transfer,
              transfer.step == .offered || transfer.step == .accepted else { return }
        let reason: LobbyTransfer.Reason = message.isOwn ? .withdrawn : transfer.step == .offered ? .declined : .stopped
        await end(message, because: reason)
        await tell(message.correspondent.node, .ended(id, reason))
    }

    // MARK: - Links

    /// A trusted peer whose Lobby ID is known is connected, and can ask for files.
    func connect(_ link: UUID, to node: Data, send: @escaping @Sendable (PeerFileMessage) async throws -> Void) async {
        guard links[link] == nil else { return }
        links[link] = Link(node: node, send: send)
    }

    /// The peer knows the Lobby ID of this computer too. It hears how files ended while it was away, and what the user
    /// has accepted goes on.
    func resume(_ link: UUID) async {
        guard let peer = links[link], !peer.isReady else { return }
        links[link]?.isReady = true
        for message in await mail.messages where message.file != nil && message.correspondent.node == peer.node {
            guard links[link] != nil else { return }
            switch (message.transfer?.step, message.transfer?.reason) {
            case (.accepted, _) where !message.isOwn: await begin(message.id, on: link)
            case (.arrived, _) where !message.isOwn: try? await peer.send(.arrived(message.id))
            // Said again at each connection: it changes nothing on a side that knows it.
            case (.ended, let reason?) where message.isOwn == (reason == .withdrawn) || reason == .gone:
                try? await peer.send(.ended(message.id, reason))
            default: break
            }
        }
    }

    func disconnect(_ link: UUID) async {
        let node = links.removeValue(forKey: link)?.node
        // All files leave the lists before the first `await`: a new link can come during it, and goes on only with
        // files that are not in them.
        let handles = incoming.filter { $0.value.link == link }.mapValues(\.handle)
            .merging(outgoing.filter { $0.value.link == link }.mapValues(\.handle)) { first, _ in first }
        incoming = incoming.filter { $0.value.link != link }
        outgoing = outgoing.filter { $0.value.link != link }
        opening = opening.filter { $0.value.link != link }
        for handle in handles.values { try? handle.close() }
        for id in handles.keys where incoming[id] == nil && outgoing[id] == nil { await mail.setProgress(nil, of: id) }
        // The next link may even have come before this one ended, and left out its files.
        for next in links.filter({ $0.value.node == node }).keys { await beginWaiting(on: next) }
    }

    private func tell(_ node: Data, _ message: PeerFileMessage) async {
        guard let link = links.values.first(where: { $0.node == node }) else { return }
        try? await link.send(message)
    }

    /// Takes what a peer says. Called for one message after the other.
    func receive(_ message: PeerFileMessage, from link: UUID) async {
        guard let peer = links[link], await !mail.isBlocked(peer.node) else { return }
        let id = switch message {
        case .get(let id, _, _), .piece(let id, _, _), .arrived(let id), .ended(let id, _): id
        }
        // Only the two whose message it is can say something about it.
        guard let offer = await mail.message(id), offer.correspondent.node == peer.node, offer.file != nil else {
            if case .get = message { try? await peer.send(.ended(id, .gone)) }
            return
        }
        let isOpen = offer.transfer?.step == .offered || offer.transfer?.step == .accepted
        switch message {
        case .get(_, let offset, let count):
            if offer.isOwn { await send(offer, at: offset, count: count, to: link) }
        case .piece(_, let offset, let data):
            await take(data, at: offset, of: id, from: link)
        case .arrived:
            guard offer.isOwn, isOpen else { return }
            closeOutgoing(id)
            await mail.setTransfer(LobbyTransfer(.arrived, path: offer.transfer?.path), of: id)
        case .ended(_, let reason):
            guard isOpen else { return }
            // Each side can only speak for itself.
            let isSenders = reason == .withdrawn
            await end(offer, because: reason == .gone || isSenders != offer.isOwn ? reason : offer.isOwn ? .stopped : .withdrawn)
        }
    }

    private func end(_ message: LobbyMessageToOne, because reason: LobbyTransfer.Reason) async {
        let id = message.id
        closeOutgoing(id)
        let file = incoming.removeValue(forKey: id)
        try? file?.handle.close()
        if !message.isOwn, message.transfer?.step == .accepted, let path = message.transfer?.path {
            try? FileManager.default.removeItem(atPath: path)
        }
        await mail.setTransfer(LobbyTransfer(.ended, because: reason, path: message.isOwn ? message.transfer?.path : nil), of: id)
        if let file { await beginWaiting(on: file.link) }
    }

    private func closeOutgoing(_ id: LobbyStamp) {
        opening[id] = nil
        try? outgoing.removeValue(forKey: id)?.handle.close()
    }

    // MARK: - Sending

    private func send(_ offer: LobbyMessageToOne, at offset: Int64, count: Int, to link: UUID) async {
        guard let peer = links[link], let file = offer.file, let transfer = offer.transfer else { return }
        let id = offer.id
        guard transfer.step == .accepted || transfer.step == .offered || transfer.reason != .withdrawn else {
            try? await peer.send(.ended(id, .withdrawn))
            return
        }
        guard (1...Self.pieceSize).contains(count), offset >= 0, offset <= file.total - Int64(count) else { return }
        if opening[id]?.link == link {
            if opening[id]?.requests.count ?? 0 < Self.window { opening[id]?.requests.append((offset, count)) }
            return
        }
        guard outgoing[id]?.link == link else {
            closeOutgoing(id)
            opening[id] = (link, [(offset, count)])
            // The other side can also take it after it had declined it.
            let accepted = transfer.step == .accepted ? transfer : LobbyTransfer(.accepted, path: transfer.path)
            if transfer.step != .accepted { await mail.setTransfer(accepted, of: id) }
            // A large file takes a while to read, and the link has other messages too.
            Task { await open(offer, accepted, for: link) }
            return
        }
        await sendPiece(of: offer, file, at: offset, count: count)
    }

    private func sendPiece(of offer: LobbyMessageToOne, _ file: LobbyFile, at offset: Int64, count: Int) async {
        let id = offer.id
        guard let source = outgoing[id], let peer = links[source.link] else { return }
        do {
            let data = try await Self.onQueue {
                var data = Data()
                if offset < file.size {
                    try source.handle.seek(toOffset: UInt64(offset))
                    data = try source.handle.read(upToCount: Int(min(Int64(count), file.size - offset))) ?? Data()
                    guard offset + Int64(data.count) == min(offset + Int64(count), file.size) else { throw PeerFileError.noSuchFile }
                }
                if data.count < count {
                    data += source.resourceFork.dropFirst(Int(offset + Int64(data.count) - file.size)).prefix(count - data.count)
                }
                return data
            }
            guard outgoing[id] != nil else { return }
            try await peer.send(.piece(id, at: offset, data))
            if outgoing[id] != nil { await mail.setProgress(offset + Int64(data.count), of: id) }
        } catch is PeerTransportError {
            // The other side asks again once it is back.
        } catch {
            guard outgoing[id] != nil else { return }
            await giveUp(offer, error)
        }
    }

    /// Opens a file that a peer wants, and sends the pieces that it has asked for meanwhile.
    private func open(_ offer: LobbyMessageToOne, _ transfer: LobbyTransfer, for link: UUID) async {
        let id = offer.id
        do {
            guard let path = transfer.path, let file = offer.file else { throw PeerFileError.noSuchFile }
            let (handle, resourceFork) = try await Self.onQueue { try Self.open(URL(fileURLWithPath: path), as: file) }
            // It can have ended, or the link, and another link can want it now.
            guard opening[id]?.link == link else { return try handle.close() }
            outgoing[id] = Outgoing(handle: handle, resourceFork: resourceFork, link: link)
            // In their order, and those that come meanwhile too: the recipient takes no others.
            while let request = opening[id]?.requests.first, opening[id]?.link == link {
                opening[id]?.requests.removeFirst()
                await sendPiece(of: offer, file, at: request.offset, count: request.count)
            }
            if opening[id]?.link == link { opening[id] = nil }
        } catch {
            guard opening[id]?.link == link else { return }
            await giveUp(offer, error)
        }
    }

    private func giveUp(_ offer: LobbyMessageToOne, _ error: any Error) async {
        logger.info("Can't send a file any more: \(error)")
        await end(offer, because: .gone)
        await tell(offer.correspondent.node, .ended(offer.id, .gone))
    }

    // MARK: - Receiving

    /// Starts to get a file that the user accepted, or leaves it for ``beginWaiting(on:)`` if enough others come.
    private func begin(_ id: LobbyStamp, on link: UUID) async {
        guard incoming[id] == nil, beginning[id] != link, !finishing.contains(id),
              incoming.values.count(where: { $0.link == link }) + beginning.values.count(where: { $0 == link }) < Self.maxFiles
        else { return }
        beginning[id] = link
        let hasBegun = await openPartialFile(id, on: link)
        if beginning[id] == link { beginning[id] = nil }
        if hasBegun { await advance(id) } else { await beginWaiting(on: link) }
    }

    /// Goes on with accepted files that have waited until others were done.
    private func beginWaiting(on link: UUID) async {
        guard let peer = links[link], peer.isReady else { return }
        for message in await mail.messages where !message.isOwn && message.transfer?.step == .accepted
            && message.correspondent.node == peer.node {
            await begin(message.id, on: link)
        }
    }

    /// Returns whether the file is in ``incoming`` now.
    private func openPartialFile(_ id: LobbyStamp, on link: UUID) async -> Bool {
        guard let message = await mail.message(id), let file = message.file, message.transfer?.step == .accepted,
              let path = message.transfer?.path else { return false }
        do {
            let (handle, size) = try await Self.onQueue {
                let handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
                var size = Int64(try handle.seekToEnd())
                if size > file.total {
                    try handle.truncate(atOffset: 0)
                    size = 0
                }
                return (handle, size)
            }
            guard await mail.message(id)?.transfer == message.transfer, links[link] != nil, incoming[id] == nil else {
                try handle.close()
                return false
            }
            incoming[id] = Incoming(file: file, handle: handle, link: link, received: size, requested: size)
            await mail.setProgress(size, of: id)
            return true
        } catch {
            logger.info("Can't go on with a file: \(error)")
            await fail(id, because: .notSaved)
            return false
        }
    }

    /// Asks for what comes next, or finishes the file.
    private func advance(_ id: LobbyStamp) async {
        guard let start = incoming[id], !start.isAsking else { return }
        // While a request is sent, the file can end and be accepted again.
        while let file = incoming[id], file.handle === start.handle, let link = links[file.link] {
            if file.received == file.file.total { return await finish(id) }
            let count = min(Int64(Self.pieceSize), file.file.total - file.requested)
            guard count > 0, file.requested - file.received < Int64(Self.window * Self.pieceSize) else {
                incoming[id]?.isAsking = false
                return
            }
            incoming[id]?.isAsking = true
            incoming[id]?.requested += count
            do {
                try await link.send(.get(id, at: file.requested, count: Int(count)))
            } catch {
                // It goes on with the next link.
                if incoming[id]?.handle === start.handle { incoming[id]?.isAsking = false }
                return
            }
        }
    }

    private func take(_ data: Data, at offset: Int64, of id: LobbyStamp, from link: UUID) async {
        guard let file = incoming[id], file.link == link, offset == file.received, !data.isEmpty,
              offset + Int64(data.count) <= file.requested else { return }
        do {
            try await Self.onQueue {
                try file.handle.seek(toOffset: UInt64(offset))
                try file.handle.write(contentsOf: data)
            }
        } catch {
            // Stopped meanwhile.
            guard incoming[id] != nil else { return }
            logger.info("Can't write a file: \(error)")
            return await fail(id, because: .notSaved)
        }
        guard incoming[id] != nil else { return }
        incoming[id]?.received += Int64(data.count)
        await mail.setProgress(file.received + Int64(data.count), of: id)
        await advance(id)
    }

    private func finish(_ id: LobbyStamp) async {
        guard let message = await mail.message(id), message.transfer?.step == .accepted, let path = message.transfer?.path,
              let file = incoming.removeValue(forKey: id) else { return }
        finishing.insert(id)
        do {
            let saved = try await Self.onQueue { try Self.install(URL(fileURLWithPath: path), file.handle, as: file.file) }
            await mail.setTransfer(LobbyTransfer(.arrived, path: saved.path), of: id)
            await tell(message.correspondent.node, .arrived(id))
        } catch {
            logger.info("Can't save a file: \(error)")
            await fail(id, because: error as? PeerFileError == .noSuchFile ? .gone : .notSaved)
        }
        finishing.remove(id)
        await beginWaiting(on: file.link)
    }

    private func fail(_ id: LobbyStamp, because reason: LobbyTransfer.Reason) async {
        guard let message = await mail.message(id), message.transfer?.step == .accepted else { return }
        await end(message, because: reason)
        await tell(message.correspondent.node, .ended(id, reason))
    }

    // MARK: - Files on this computer

    private static let queue = DispatchQueue(label: "com.codebutler.aftertalk.peer-files", attributes: .concurrent)

    /// Disks can take long, and a whole file is read for its digest.
    private static func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<T, any Error>) in
            queue.async { done.resume(with: Result(catching: body)) }
        }
    }

    private static func describe(_ url: URL) throws -> LobbyFile {
        let name = url.lastPathComponent
        // The one that an alias points to.
        let url = url.resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { throw PeerFileError.unreadable(name) }
        guard attributes[.type] as? FileAttributeType == .typeRegular, let safeName = LobbyFile.safeName(name) else {
            throw PeerFileError.notAFile(name)
        }
        let resourceFork = MetadataPreserver.readResourceFork(at: url.path) ?? Data()
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw PeerFileError.unreadable(name) }
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        guard size <= LobbyFile.maxSize, resourceFork.count <= LobbyFile.maxResourceSize else { throw PeerFileError.tooLarge(name) }
        let info = MetadataPreserver.getFinderInfo(at: url.path)
        return LobbyFile(
            name: safeName, size: size, resourceSize: Int64(resourceFork.count), type: info?.fileType.value ?? 0,
            creator: info?.creator.value ?? 0, flags: info?.finderFlags.rawValue ?? 0,
            created: attributes[.creationDate] as? Date, modified: attributes[.modificationDate] as? Date,
            digest: try digest(of: handle, size: size, and: resourceFork)
        )
    }

    private static func digest(of handle: FileHandle, size: Int64, and resourceFork: Data = Data()) throws -> Data {
        var hash = SHA256(), left = size
        try handle.seek(toOffset: 0)
        while left > 0 {
            guard let data = try handle.read(upToCount: Int(min(left, 1 << 20))), !data.isEmpty else { throw PeerFileError.noSuchFile }
            hash.update(data: data)
            left -= Int64(data.count)
        }
        hash.update(data: resourceFork)
        return Data(hash.finalize())
    }

    /// The file that was offered, if it is still the same. Nobody has allowed another one to be sent.
    private static func open(_ url: URL, as file: LobbyFile) throws -> (FileHandle, Data) {
        let url = url.resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let resourceFork = MetadataPreserver.readResourceFork(at: url.path) ?? Data()
        guard attributes[.type] as? FileAttributeType == .typeRegular, resourceFork.count == file.resourceSize,
              abs((attributes[.modificationDate] as? Date ?? .distantPast).timeIntervalSince(file.modified ?? .distantPast)) < 1
        else { throw PeerFileError.noSuchFile }
        let handle = try FileHandle(forReadingFrom: url)
        guard try handle.seekToEnd() == UInt64(file.size), try digest(of: handle, size: file.size, and: resourceFork) == file.digest else {
            try? handle.close()
            throw PeerFileError.noSuchFile
        }
        return (handle, resourceFork)
    }

    /// An empty file in the folder where it will stay, which shows that something is coming.
    private static func createPartialFile(for file: LobbyFile, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(LocalNaming.uniqueName(for: file.name + ".part", in: folder))
        try Data().write(to: url, options: .withoutOverwriting)
        return url
    }

    /// Checks a file that is complete, gives it its name and its Mac metadata, and tells macOS that it came from
    /// another computer.
    private static func install(_ url: URL, _ handle: FileHandle, as file: LobbyFile) throws -> URL {
        defer { try? handle.close() }
        guard try digest(of: handle, size: file.total) == file.digest else { throw PeerFileError.noSuchFile }
        try handle.seek(toOffset: UInt64(file.size))
        let resourceFork = try handle.readToEnd() ?? Data()
        try handle.truncate(atOffset: UInt64(file.size))
        try handle.close()
        url.markAsDownloaded()
        let folder = url.deletingLastPathComponent()
        let final = folder.appendingPathComponent(LocalNaming.uniqueName(for: file.name, in: folder, withMetadata: true))
        // Refuses to replace a file that appeared meanwhile.
        try FileManager.default.moveItem(at: url, to: final)
        do {
            try writeMetadata(of: file, resourceFork, to: final)
        } catch {
            try? FileManager.default.removeItem(at: final)
            throw error
        }
        return final
    }

    private static func writeMetadata(of file: LobbyFile, _ resourceFork: Data, to url: URL) throws {
        var info = FinderInfo()
        info.fileType = FourCharCode(file.type)
        info.creator = FourCharCode(file.creator)
        info.finderFlags = FinderFlags(rawValue: file.flags)
        let hasInfo = file.type != 0 || file.creator != 0 || file.flags != 0
        if !resourceFork.isEmpty {
            // A program without it is lost.
            try MetadataPreserver.writeResourceFork(resourceFork, at: url.path, finderInfo: hasInfo ? info : nil)
        } else if hasInfo {
            MetadataPreserver.setFinderInfo(info, at: url.path)
        }
        var dates: [FileAttributeKey: Any] = [:]
        dates[.creationDate] = file.created
        dates[.modificationDate] = file.modified
        try? FileManager.default.setAttributes(dates, ofItemAtPath: url.path)
    }
}

#endif
