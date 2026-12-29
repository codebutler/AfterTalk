// PPCResponder.swift
// PPCToolbox
//
// Lightweight in-memory Program Linking (`PPCToolBox`) responders over `ADSPListener`
// (Classic AppleTalk) and TCP port 3031 (`EPPCResponder`, Mac OS 9.2.2 `eppc://`) for
// virtual loopback testing and local simulation of Classic Mac OS 7–9 scriptable
// applications (Finder, SimpleText, Script Editor).
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapters 3–8 & 11.
// - *Inside AppleTalk, Second Edition* (1990), Chapter 7 (NBP) & Chapter 12 (ADSP).
// - System 7.6.1 / Mac OS 8.1 `System` -> `lpch` ID `31`, `PACK 8`, `scod -16463`.
// - Mac OS 9.2.2 `System` -> `nlib` ID `-20987` (`PPCToolbox` PEF):
//   `FUN_10006b54`/`6e7c` symmetric `'PPCT'` handshake, `FUN_10008d70`/`8e80` two-message
//   `'LPRT'`/`'LRSP'`, `FUN_10008518`/`87ec`/`89ac`/`8a6c` `'SREJ'` codes `1..7` & TCP guest
//   rejection (`6` = `-932`), `FUN_10007670`/`76a4` `'SAPT'`/`'UREJ'`, `FUN_10009044`/`9304`
//   12-byte `PPCWrite`/`PPCRead`, `FUN_100029fc`/`2c9c`/`2df0` 20-byte COBS-ZPE trailer +
//   chained Mac OS 9 16-byte-inner HMAC-SHA1 (`FUN_1000c41c @ 0x1000c4a0`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import NIOCore
import NIOPosix
#endif
public import AppleTalkCore
import Logging

private let ppcResponderLogger = Logger(label: "com.codebutler.aftertalk.ppc.responder")

/// Handler callback invoked when a remote client sends an ``AppleEvent`` to a virtual
/// application hosted by ``PPCResponder``.
public typealias PPCAppleEventHandler = @Sendable (AppleEvent) async -> AppleEvent

/// Optional application-level session-start gate mirroring Classic `PPCInform` -> `PPCAccept`
/// / `PPCReject(rejectInfo)` (`'UREJ'`, `userRejectErr = -912`, `nlib -20987` `FUN_100076a4`).
/// Return `nil` to accept the session (`'SAPT'`), or a 32-bit `rejectInfo` to reject via `'UREJ'`.
public typealias PPCSessionRejectHandler = @Sendable (PPCPortRec, UInt32) async -> UInt32?

/// Description of a virtual linkable Classic Mac OS application hosted by ``PPCResponder``
/// or ``EPPCResponder``.
public struct PPCVirtualApplication: Sendable {
    /// Advertised `PortInfoRec` (name, script, creator/type, `authRequired`).
    public let portInfo: PortInfoRec
    /// Optional `'aete'` scripting dictionary returned automatically on `GetAETE` (`'ascr'`/`'gdte'`).
    public let dictionary: AETEDictionary?
    /// Custom Apple Event handler; falls back to built-in default responses for `GetAETE`,
    /// Required Suite, and Finder Suite when `nil`.
    public let handler: PPCAppleEventHandler?
    /// Optional application-level `PPCReject(rejectInfo)` hook invoked after system/auth checks pass.
    public let sessionRejectHandler: PPCSessionRejectHandler?

    public init(
        portInfo: PortInfoRec,
        dictionary: AETEDictionary? = nil,
        handler: PPCAppleEventHandler? = nil,
        sessionRejectHandler: PPCSessionRejectHandler? = nil
    ) {
        self.portInfo = portInfo
        self.dictionary = dictionary
        self.handler = handler
        self.sessionRejectHandler = sessionRejectHandler
    }
}

/// Built-in Classic Mac OS `'aete'` dictionary presets (Finder & SimpleText) useful for
/// loopback tests, mock responders, and GUI demonstration seeding.
public enum PPCBuiltinDictionaries {
    /// Realistic Classic Mac OS Finder `'aete'` scripting dictionary covering Required,
    /// Core, and Finder suites (`oapp`, `odoc`, `quit`, `getd`, `rest`, `shut`, `snoz`, `empt`).
    public static let finder = AETEDictionary(
        majorVersion: 1,
        minorVersion: 0,
        languageCode: 0,
        scriptCode: 0,
        suites: [
            AETESuite(
                name: "Standard Suite",
                description: "Common terms for most applications",
                suiteID: AEConstants.classCore,
                level: 1,
                version: 1,
                events: [
                    AETEEvent(
                        name: "open",
                        description: "Open the specified object(s)",
                        eventClass: AEConstants.classRequired,
                        eventID: AEConstants.eventOpenDocuments,
                        directParameter: AETEEventSlot(
                            type: AEConstants.typeAlias,
                            description: "list of objects to open",
                            flags: 0x4000 // listOfItems
                        )
                    ),
                    AETEEvent(
                        name: "quit",
                        description: "Quit the application",
                        eventClass: AEConstants.classRequired,
                        eventID: AEConstants.eventQuitApplication,
                        parameters: [
                            AETEParameter(
                                name: "saving",
                                keyword: "savo",
                                type: "savo",
                                description: "specifies whether to save currently open documents",
                                flags: 0xA000 // optional + enumerated
                            )
                        ]
                    ),
                    AETEEvent(
                        name: "get",
                        description: "Get the data for an object",
                        eventClass: AEConstants.classCore,
                        eventID: AEConstants.eventGetData,
                        reply: AETEEventSlot(type: AEConstants.typeWildCard, description: "the data from the object"),
                        directParameter: AETEEventSlot(type: AEConstants.typeObjectSpecifier, description: "the object whose data is to be returned")
                    ),
                    AETEEvent(
                        name: "count",
                        description: "Return the number of elements of a particular class within an object",
                        eventClass: AEConstants.classCore,
                        eventID: AEConstants.eventCountElements,
                        reply: AETEEventSlot(type: AEConstants.typeSInt32, description: "the number of elements"),
                        directParameter: AETEEventSlot(type: AEConstants.typeObjectSpecifier, description: "the object whose elements are to be counted"),
                        parameters: [
                            AETEParameter(name: "each", keyword: "kocl", type: AEConstants.typeType, description: "the class of the elements to be counted")
                        ]
                    ),
                ],
                classes: [
                    AETEClass(
                        name: "application",
                        classID: "capp",
                        description: "The Finder application",
                        properties: [
                            AETEProperty(name: "name", propertyID: "pnam", propertyClass: AEConstants.typeChar, description: "the name of the application", flags: 0x0000),
                            AETEProperty(name: "version", propertyID: "vers", propertyClass: AEConstants.typeChar, description: "the version of the Finder", flags: 0x0000),
                            AETEProperty(name: "frontmost", propertyID: "pisf", propertyClass: AEConstants.typeBoolean, description: "Is the Finder the frontmost process?", flags: 0x1000),
                        ],
                        elements: [
                            AETEElement(elementClass: "cwin", keyForms: [AEConstants.formAbsolutePosition, AEConstants.formName]),
                            AETEElement(elementClass: "cdis", keyForms: [AEConstants.formAbsolutePosition, AEConstants.formName]),
                        ]
                    ),
                    AETEClass(
                        name: "window",
                        classID: "cwin",
                        description: "A Finder window",
                        properties: [
                            AETEProperty(name: "name", propertyID: "pnam", propertyClass: AEConstants.typeChar, description: "the title of the window", flags: 0x0000),
                            AETEProperty(name: "index", propertyID: "pidx", propertyClass: AEConstants.typeSInt32, description: "the front-to-back ordering of the window", flags: 0x1000),
                        ]
                    ),
                ],
                enumerations: [
                    AETEEnumeration(
                        enumerationID: "savo",
                        enumerators: [
                            AETEEnumerator(name: "yes", enumeratorID: "yes ", comment: "Save objects now"),
                            AETEEnumerator(name: "no", enumeratorID: "no  ", comment: "Do not save objects"),
                            AETEEnumerator(name: "ask", enumeratorID: "ask ", comment: "Ask the user whether to save"),
                        ]
                    )
                ]
            ),
            AETESuite(
                name: "Finder Suite",
                description: "Objects and Events for the Classic Mac OS Finder",
                suiteID: AEConstants.classFinder,
                level: 1,
                version: 1,
                events: [
                    AETEEvent(
                        name: "restart",
                        description: "Restart the computer",
                        eventClass: AEConstants.classFinder,
                        eventID: AEConstants.eventRestart
                    ),
                    AETEEvent(
                        name: "shut down",
                        description: "Shut Down the computer",
                        eventClass: AEConstants.classFinder,
                        eventID: AEConstants.eventShutDown
                    ),
                    AETEEvent(
                        name: "sleep",
                        description: "Put the computer to sleep",
                        eventClass: AEConstants.classFinder,
                        eventID: AEConstants.eventSleep
                    ),
                    AETEEvent(
                        name: "empty",
                        description: "Empty the trash",
                        eventClass: AEConstants.classFinder,
                        eventID: AEConstants.eventEmptyTrash
                    ),
                ],
                classes: [
                    AETEClass(
                        name: "disk",
                        classID: "cdis",
                        description: "A mounted volume",
                        properties: [
                            AETEProperty(name: "name", propertyID: "pnam", propertyClass: AEConstants.typeChar, description: "the name of the disk", flags: 0x1000),
                            AETEProperty(name: "capacity", propertyID: "capa", propertyClass: AEConstants.typeSInt32, description: "the total bytes on the disk", flags: 0x0000),
                            AETEProperty(name: "startup", propertyID: "istd", propertyClass: AEConstants.typeBoolean, description: "Is this the startup disk?", flags: 0x0000),
                        ]
                    ),
                ]
            ),
        ]
    )

    /// Realistic Classic Mac OS SimpleText `'aete'` scripting dictionary.
    public static let simpleText = AETEDictionary(
        majorVersion: 1,
        minorVersion: 0,
        languageCode: 0,
        scriptCode: 0,
        suites: [
            AETESuite(
                name: "Required Suite",
                description: "Every application supports open, print, run, and quit",
                suiteID: AEConstants.classRequired,
                level: 1,
                version: 1,
                events: [
                    AETEEvent(name: "run", description: "Sent to an application when it is double-clicked", eventClass: AEConstants.classRequired, eventID: AEConstants.eventOpenApplication),
                    AETEEvent(name: "open", description: "Open the specified document(s)", eventClass: AEConstants.classRequired, eventID: AEConstants.eventOpenDocuments, directParameter: AETEEventSlot(type: AEConstants.typeAlias, description: "document aliases", flags: 0x4000)),
                    AETEEvent(name: "quit", description: "Quit SimpleText", eventClass: AEConstants.classRequired, eventID: AEConstants.eventQuitApplication),
                ]
            ),
            AETESuite(
                name: "SimpleText Suite",
                description: "SimpleText text document properties",
                suiteID: "ttxt",
                level: 1,
                version: 1,
                events: [
                    AETEEvent(
                        name: "get",
                        description: "Read document text or window title",
                        eventClass: AEConstants.classCore,
                        eventID: AEConstants.eventGetData,
                        reply: AETEEventSlot(type: AEConstants.typeChar, description: "text value"),
                        directParameter: AETEEventSlot(type: AEConstants.typeObjectSpecifier, description: "target property")
                    )
                ],
                classes: [
                    AETEClass(
                        name: "document",
                        classID: "docu",
                        description: "A SimpleText document",
                        properties: [
                            AETEProperty(name: "name", propertyID: "pnam", propertyClass: AEConstants.typeChar, description: "document filename", flags: 0x0000),
                            AETEProperty(name: "modified", propertyID: "imod", propertyClass: AEConstants.typeBoolean, description: "Has the document been modified?", flags: 0x0000),
                        ]
                    )
                ]
            ),
        ]
    )
}

/// In-memory Program Linking (`PPCToolBox`) responder listening on an ``ADSPListener``.
///
/// Implements the authentic Classic Mac OS 7.6.1 / 8.1 / 9.2.2 ADSP PPC Toolbox wire protocol:
/// - Serves NBP `<hostName>:PPCToolBox@<zone>`.
/// - Responds to `IPCListPorts` (`'LPRT'`) with TWO EOM-delimited messages:
///   (1) `PortInfoRec[]` (chunked up to 7 entries = 518 B per write, `FUN_10008d70`), then
///   (2) 6-byte `'LRSP'` + `UInt16 BE actualCount` (`FUN_10008e80`).
/// - Authenticates `PPCStart` (`'SREQ'`) using Guest or Users & Groups DES challenge-response
///   (`'ACNT'`/`'ARSP'`), emitting `'SAPT'` + `BE32(0)` on accept, `'SREJ'` (`1..7`) on system/auth
///   errors, and `'UREJ'` strictly for application-level `PPCReject(rejectInfo)`.
/// - Exchanges 12-byte-header `PPCWrite`/`PPCRead` blocks carrying 36-byte `HighLevelEventMsg` +
///   Classic wire `'aevt'` payloads until the peer closes the ADSP connection (`PPCEnd`).
public actor PPCResponder {
    /// NBP machine name advertised as `<hostName>:PPCToolBox@<zone>`.
    public nonisolated let hostName: String
    /// AppleTalk zone name.
    public nonisolated let zone: String

    private let listener: ADSPListener
    private var applications: [PPCVirtualApplication]
    private var users: [String: String]
    private var allowGuest: Bool
    private var nextSessionRefNum: UInt32 = 1
    private var acceptLoopTask: Task<Void, Never>?
    private var activeClientTasks: [UUID: Task<Void, Never>] = [:]
    private var isStopped = false
    /// Log of all Apple Events received across sessions (for test assertions).
    public private(set) var receivedEvents: [(appName: String, event: AppleEvent)] = []

    /// Bound AppleTalk socket address of the `PPCToolBox` listener.
    public nonisolated var address: AppleTalkAddress? {
        listener.localAddress
    }

    /// Start a new `PPCResponder` listening on `node` with NBP registration
    /// `<hostName>:PPCToolBox@<zone>`.
    public static func start(
        on node: AppleTalkNode,
        hostName: String = "Macintosh",
        zone: String = "*",
        socket: UInt8? = nil,
        applications: [PPCVirtualApplication],
        users: [String: String] = [:],
        allowGuest: Bool = true,
        configuration: ADSPConfiguration = .standard
    ) async throws -> PPCResponder {
        let listener = try await ADSPListener.listen(
            on: node,
            socket: socket,
            nbpName: (object: hostName, type: PPCConstants.nbpType, zone: zone),
            configuration: configuration
        )
        let responder = PPCResponder(
            hostName: hostName,
            zone: zone,
            listener: listener,
            applications: applications,
            users: users,
            allowGuest: allowGuest
        )
        await responder.beginAccepting()
        return responder
    }

    private init(
        hostName: String,
        zone: String,
        listener: ADSPListener,
        applications: [PPCVirtualApplication],
        users: [String: String],
        allowGuest: Bool
    ) {
        self.hostName = hostName
        self.zone = zone
        self.listener = listener
        self.applications = applications
        self.users = users
        self.allowGuest = allowGuest
    }

    /// Stop listening and close all active client sessions.
    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        acceptLoopTask?.cancel()
        acceptLoopTask = nil
        let tasks = Array(activeClientTasks.values)
        activeClientTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        await listener.close()
        for task in tasks {
            await task.value
        }
    }

    private func beginAccepting() {
        acceptLoopTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let conn = try await self.listener.accept()
                    let taskID = UUID()
                    let task = Task<Void, Never> { [weak self] in
                        await self?.handleConnection(conn, taskID: taskID)
                    }
                    await self.trackClientTask(id: taskID, task: task)
                } catch {
                    return
                }
            }
        }
    }

    private func trackClientTask(id: UUID, task: Task<Void, Never>) {
        if isStopped {
            task.cancel()
            return
        }
        activeClientTasks[id] = task
    }

    private func removeClientTask(id: UUID) {
        activeClientTasks.removeValue(forKey: id)
    }

    private func recordEvent(appName: String, event: AppleEvent) {
        receivedEvents.append((appName: appName, event: event))
    }

    private func allocateSessionRefNum() -> UInt32 {
        let ref = nextSessionRefNum
        nextSessionRefNum &+= 1
        return ref
    }

    private func matchingPorts(template: PPCPortRec, startIndex: UInt16, requestCount: UInt16) -> [PortInfoRec] {
        let matched = applications.map(\.portInfo).filter { $0.port.matches(template: template) }
        let start = Int(startIndex)
        guard start < matched.count else { return [] }
        let end = min(matched.count, start + Int(requestCount))
        return Array(matched[start..<end])
    }

    /// Exact `PPCPortRec` lookup matching Classic Mac OS `PPCStart` (`'SREQ'`,
    /// `nlib -20987` `FUN_10008518`/`FUN_100087ec`, `04-ppc-eppc.md` §2.4).
    ///
    /// Classic Mac OS does NOT accept wildcard `"="` on `'SREQ'` (wildcards are valid only in
    /// `IPCListPorts` `'LPRT'`), rejecting mismatched `(name, portKindSelector, union)` with
    /// `'SREJ'` code `2` (`destPortErr = -906`).
    private func findApplication(matching port: PPCPortRec) -> PPCVirtualApplication? {
        applications.first { $0.portInfo.port == port }
    }

    private func passwordForUser(_ username: String) -> String? {
        // Classic Mac OS Users & Groups usernames are case-insensitive.
        if let exact = users[username] { return exact }
        return users.first { $0.key.lowercased() == username.lowercased() }?.value
    }

    private func handleConnection(_ conn: ADSPConnection, taskID: UUID) async {
        defer {
            Task {
                await conn.close()
                self.removeClientTask(id: taskID)
            }
        }

        guard let firstFrame = try? await readADSPMessage(from: conn),
              let firstMsg = try? PPCControlMessage.decode(firstFrame) else {
            return
        }

        switch firstMsg {
        case .listPorts(let startIndex, let reqCount, let matchPort, _):
            let ports = matchingPorts(template: matchPort, startIndex: startIndex, requestCount: reqCount)
            // Message 1 (`nlib -20987` `FUN_10008d70`): send up to 7 PortInfoRec entries (518 B)
            // per `dspWrite` with eom=false on intermediate chunks and eom=true on the final chunk
            // (0-byte eom=true write when empty).
            if ports.isEmpty {
                try? await conn.send(Data(), eom: true)
            } else {
                var idx = 0
                while idx < ports.count {
                    let end = min(ports.count, idx + PPCConstants.listPortsChunkCount)
                    let chunk = PPCControlMessage.encodePortInfoList(Array(ports[idx..<end]))
                    try? await conn.send(chunk, eom: end == ports.count)
                    idx = end
                }
            }
            // Message 2 (`nlib -20987` `FUN_10008e80` / `lpch 31` `FUN_0000454a`):
            // mandatory 6-byte `'LRSP'` + BE16 actualCount with eom=true.
            let trailer = PPCControlMessage.listPortsResponse(actualCount: UInt16(ports.count)).encode()
            try? await conn.send(trailer, eom: true)
            try? await conn.flush()

        case .sessionStart(let userData, let srcPort, let dstPort, _, let userName):
            guard let targetApp = findApplication(matching: dstPort) else {
                // 'SREJ' code 2 = destPortErr (-906): destination port does not exist.
                try? await conn.send(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.destPortNotFound.rawValue).encode(),
                    eom: true
                )
                try? await conn.flush()
                return
            }

            // Perform system/Users & Groups authentication checks (`nlib -20987` `FUN_100087ec`/`89ac`).
            // All system & auth errors return 'SREJ' (NEVER 'UREJ').
            let isGuestRequest = userName.isEmpty
            if isGuestRequest {
                if targetApp.portInfo.authRequired || !allowGuest {
                    // 'SREJ' code 6 = guestNotAllowedErr (-932).
                    try? await conn.send(
                        PPCControlMessage.sessionReject(code: PPCSessionRejectCode.guestNotAllowed.rawValue).encode(),
                        eom: true
                    )
                    try? await conn.flush()
                    return
                }
            } else {
                guard let storedPassword = passwordForUser(userName) else {
                    // 'SREJ' code 3 = noUserNameErr (-911).
                    try? await conn.send(
                        PPCControlMessage.sessionReject(code: PPCSessionRejectCode.noUserName.rawValue).encode(),
                        eom: true
                    )
                    try? await conn.flush()
                    return
                }
                let challenge = PPCCrypto.randomChallenge()
                try? await conn.send(PPCControlMessage.authContinue(challenge: challenge).encode(), eom: true)

                guard let authReplyData = try? await readADSPMessage(from: conn),
                      let authReply = try? PPCControlMessage.decode(authReplyData),
                      case .authResponse(let clientEncrypted) = authReply else {
                    // 'SREJ' code 4 = authFailErr (-927).
                    try? await conn.send(
                        PPCControlMessage.sessionReject(code: PPCSessionRejectCode.authFail.rawValue).encode(),
                        eom: true
                    )
                    try? await conn.flush()
                    return
                }

                let expected = (try? PPCCrypto.classicDESResponse(challenge: challenge, password: storedPassword)) ?? Data()
                guard PPCCrypto.constantTimeEqual(clientEncrypted, expected) else {
                    // 'SREJ' code 4 = authFailErr (-927).
                    try? await conn.send(
                        PPCControlMessage.sessionReject(code: PPCSessionRejectCode.authFail.rawValue).encode(),
                        eom: true
                    )
                    try? await conn.flush()
                    return
                }
            }

            // Optional application-level PPCReject(rejectInfo) -> 'UREJ' (`userRejectErr = -912`).
            if let rejectHandler = targetApp.sessionRejectHandler,
               let rejectInfo = await rejectHandler(srcPort, userData) {
                try? await conn.send(PPCControlMessage.userReject(rejectInfo: rejectInfo).encode(), eom: true)
                try? await conn.flush()
                return
            }

            let localRef = allocateSessionRefNum()
            // Authentic 'SAPT' is 8 bytes: 'SAPT' + BE32(0) (no wire sessionRefNum).
            try? await conn.send(PPCControlMessage.sessionAccept.encode(), eom: true)
            ppcResponderLogger.debug("Accepted PPC session localRef=\(localRef) for '\(targetApp.portInfo.port.name)'")

            // Enter session data loop handling 12-byte PPCWrite/PPCRead blocks until peer closes (PPCEnd).
            await runSessionLoop(conn: conn, app: targetApp)

        default:
            return
        }
    }

    private func runSessionLoop(conn: ADSPConnection, app: PPCVirtualApplication) async {
        while !Task.isCancelled {
            guard let frame = try? await readADSPMessage(from: conn) else {
                return
            }
            guard let block = try? PPCMessageBlock.decode(frame, more: false) else {
                return
            }
            guard let event = try? AEDescCodec.decodePPCAppleEventPayload(block.data) else {
                continue
            }
            recordEvent(appName: app.portInfo.port.name, event: event)

            let reply = await dispatchVirtualAppleEvent(event, to: app)
            if let encodedReply = try? AEDescCodec.encodeClassicPPCAppleEvent(
                reply,
                postingOptions: PPCConstants.postingReceiverIDIsSessionID
            ) {
                // Classic reply uses blockCreator='aevt', blockType='ansr', userData=0
                // (PACK 8 FUN_00004bf6 & scod -16463 @ 0x7090).
                let replyBlock = PPCMessageBlock(
                    blockCreator: reply.eventClass,
                    blockType: reply.eventID,
                    userData: 0,
                    more: false,
                    data: encodedReply
                )
                try? await conn.send(replyBlock.encode(), eom: true)
            }
        }
    }
}

/// Shared Apple Event dispatcher used by both ``PPCResponder`` (ADSP) and ``EPPCResponder`` (TCP 3031).
internal func dispatchVirtualAppleEvent(_ event: AppleEvent, to app: PPCVirtualApplication) async -> AppleEvent {
    // Handle GetAETE ('ascr'/'gdte') automatically when the virtual app supplies a dictionary.
    if event.eventClass == AEConstants.classAppleScript && event.eventID == AEConstants.eventGetAETE {
        if let dict = app.dictionary {
            return AppleEvent.reply(to: event, directObject: .aete(AETEDecoder.encode(dict)))
        }
        return AppleEvent.reply(to: event, errorNumber: -192, errorString: "No scripting dictionary ('aete') available")
    }

    if let custom = app.handler {
        return await custom(event)
    }

    // Built-in default replies for Required / Finder suites (accepting both authentic 7.6.1
    // Finder 'snoz' and legacy AERegistry.h 'slep' for sleep).
    switch (event.eventClass, event.eventID) {
    case (AEConstants.classRequired, AEConstants.eventOpenApplication),
         (AEConstants.classRequired, AEConstants.eventOpenDocuments),
         (AEConstants.classRequired, AEConstants.eventQuitApplication),
         (AEConstants.classFinder, AEConstants.eventRestart),
         (AEConstants.classFinder, AEConstants.eventShutDown),
         (AEConstants.classFinder, AEConstants.eventSleep),
         (AEConstants.classFinder, AEConstants.eventSleepLegacy),
         (AEConstants.classFinder, AEConstants.eventEmptyTrash):
        return AppleEvent.reply(to: event, errorNumber: 0)
    case (AEConstants.classCore, AEConstants.eventGetData):
        if case .objectSpecifier(let spec) = event.directObject,
           spec.keyForm == AEConstants.formPropertyID,
           case .type(let prop) = spec.keyData {
            if prop == "pnam" {
                return AppleEvent.reply(to: event, directObject: .text(app.portInfo.port.name))
            } else if prop == "vers" {
                return AppleEvent.reply(to: event, directObject: .text("9.2.2"))
            }
        }
        return AppleEvent.reply(to: event, directObject: .text(app.portInfo.port.name))
    default:
        return AppleEvent.reply(to: event, errorNumber: -1708, errorString: "Event not handled")
    }
}

// MARK: - Mac OS 9.2.2 EPPC Responder (TCP Port 3031, Non-WASI)

#if !os(WASI)

/// Lightweight in-memory Mac OS 9.2.2 `eppc://` (TCP port 3031) responder implementing the
/// authentic wire protocol verified in Mac OS 9.2.2 `System` -> `nlib -20987 PPCToolbox`:
/// - Symmetric 12-byte `'PPCT'` handshake (`'PPCT' + BE32(0) + BE32(0)`, `FUN_10006e7c`/`6b54`).
/// - COBS-ZPE `0x00`-delimited framing (`FUN_1000bf9c`/`c10c`) with mandatory 20-byte trailer on
///   every frame (20 zero bytes before `'SAPT'`, chained Mac OS 9 16-byte-inner HMAC-SHA1 after
///   `'SAPT'`, `FUN_100029fc`/`2c9c`/`2df0`).
/// - Two-message `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` port listing (`FUN_10008d70`/`8e80`).
/// - Unconditional Guest rejection over TCP 3031 with `'SREJ'` code `6` (`guestNotAllowedErr = -932`,
///   `FUN_100087ec @ 0x100088c8`).
/// - PBKDF2-HMAC-MacOS9 (16-byte inner digest quirk, `FUN_1000c41c @ 0x1000c4a0`) + DES challenge
///   response (`'ACNT'`/`'ARSP'`), `'SAPT'` (`'SAPT' + BE32(0)`), `'SREJ'` (`1..7`), and `'UREJ'`.
/// - 12-byte `PPCWrite`/`PPCRead` block framing + 36-byte `HighLevelEventMsg` + Classic wire `'aevt'`.
public actor EPPCResponder {
    /// Bound TCP port (e.g. ephemeral port when started with `port: 0` for loopback testing).
    public nonisolated let boundPort: UInt16

    private let serverChannel: any Channel
    private var applications: [PPCVirtualApplication]
    private var users: [String: String]
    private var activeClientTasks: [UUID: Task<Void, Never>] = [:]
    private var activeChannels: [UUID: any Channel] = [:]
    private var isStopped = false
    /// Log of all Apple Events received across TCP 3031 sessions (for test assertions).
    public private(set) var receivedEvents: [(appName: String, event: AppleEvent)] = []
    /// Log of raw 12-byte PPC block headers observed on the wire (for test assertions).
    public private(set) var receivedBlockHeaders: [(creator: AEFourCC, type: AEFourCC, userData: UInt32)] = []

    /// Start a new Mac OS 9.2.2 `eppc://` TCP responder bound to `host:port` (pass `port: 0`
    /// to bind an ephemeral loopback port for tests).
    public static func start(
        host: String = "127.0.0.1",
        port: UInt16 = PPCConstants.defaultEPPCPort,
        applications: [PPCVirtualApplication],
        users: [String: String] = [:]
    ) async throws -> EPPCResponder {
        let group = NIOSingletons.posixEventLoopGroup
        let box = EPPCResponderBox()

        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 32)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { childChannel in
                    let queue = EPPCInboundQueue()
                    return childChannel.pipeline.addHandler(EPPCByteCollectorHandler(queue: queue)).map {
                        Task {
                            if let responder = await box.get() {
                                await responder.spawnConnection(channel: childChannel, queue: queue)
                            } else {
                                queue.finish()
                                childChannel.close(promise: nil)
                            }
                        }
                    }
                }

            let serverChannel = try await bootstrap.bind(host: host, port: Int(port)).get()
            let actualPort = UInt16(serverChannel.localAddress?.port ?? Int(port))
            let responder = EPPCResponder(
                boundPort: actualPort,
                serverChannel: serverChannel,
                applications: applications,
                users: users
            )
            await box.set(responder)
            return responder
        } catch {
            await box.fail()
            throw error
        }
    }

    private init(
        boundPort: UInt16,
        serverChannel: any Channel,
        applications: [PPCVirtualApplication],
        users: [String: String]
    ) {
        self.boundPort = boundPort
        self.serverChannel = serverChannel
        self.applications = applications
        self.users = users
    }

    /// Stop accepting connections, close active sessions, and await session teardown.
    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        let tasks = Array(activeClientTasks.values)
        let channels = Array(activeChannels.values)
        activeClientTasks.removeAll()
        activeChannels.removeAll()
        for task in tasks {
            task.cancel()
        }
        for ch in channels {
            if ch.isActive {
                try? await ch.close().get()
            }
        }
        if serverChannel.isActive {
            try? await serverChannel.close().get()
        }
        for task in tasks {
            await task.value
        }
    }

    private func spawnConnection(channel: any Channel, queue: EPPCInboundQueue) {
        guard !isStopped else {
            queue.finish()
            channel.close(promise: nil)
            return
        }
        let taskID = UUID()
        activeChannels[taskID] = channel
        let task = Task<Void, Never> { [weak self] in
            await self?.handleConnection(channel: channel, queue: queue, taskID: taskID)
        }
        activeClientTasks[taskID] = task
    }

    private func removeClientTask(id: UUID) {
        activeClientTasks.removeValue(forKey: id)
        activeChannels.removeValue(forKey: id)
    }

    private func recordEvent(appName: String, event: AppleEvent, block: PPCMessageBlock) {
        receivedEvents.append((appName: appName, event: event))
        receivedBlockHeaders.append((creator: block.blockCreator, type: block.blockType, userData: block.userData))
    }

    private func matchingPorts(template: PPCPortRec, startIndex: UInt16, requestCount: UInt16) -> [PortInfoRec] {
        let matched = applications.map(\.portInfo).filter { $0.port.matches(template: template) }
        let start = Int(startIndex)
        guard start < matched.count else { return [] }
        let end = min(matched.count, start + Int(requestCount))
        return Array(matched[start..<end])
    }

    /// Exact `PPCPortRec` lookup matching Classic Mac OS `PPCStart` (`'SREQ'`,
    /// `nlib -20987` `FUN_10008518`/`FUN_100087ec`, `04-ppc-eppc.md` §2.4).
    ///
    /// Classic Mac OS does NOT accept wildcard `"="` on `'SREQ'` (wildcards are valid only in
    /// `IPCListPorts` `'LPRT'`), rejecting mismatched `(name, portKindSelector, union)` with
    /// `'SREJ'` code `2` (`destPortErr = -906`).
    private func findApplication(matching port: PPCPortRec) -> PPCVirtualApplication? {
        applications.first { $0.portInfo.port == port }
    }

    private func passwordForUser(_ username: String) -> String? {
        if let exact = users[username] { return exact }
        return users.first { $0.key.lowercased() == username.lowercased() }?.value
    }

    private func handleConnection(channel: any Channel, queue: EPPCInboundQueue, taskID: UUID) async {
        let conn = EPPCServerConnection(channel: channel, queue: queue)
        await runConnection(conn)
        await conn.close()
        removeClientTask(id: taskID)
    }

    private func runConnection(_ conn: EPPCServerConnection) async {

        // 1. Symmetric 12-byte 'PPCT' handshake (`nlib -20987` `FUN_10006e7c`/`6b54`).
        do {
            let local = EPPCHandshake.macOS9
            try await conn.writeRaw(local.encode())
            let peerBytes = try await conn.readExact(EPPCHandshake.wireSize)
            let peer = try EPPCHandshake.decode(peerBytes)
            guard local.negotiate(with: peer) != nil else {
                return
            }
        } catch {
            return
        }

        // 2. First COBS-ZPE control message ('LPRT' or 'SREQ'), carrying 20 zero trailer bytes.
        guard let firstFrame = try? await conn.receiveCOBSFrame(),
              let firstMsg = try? PPCControlMessage.decode(firstFrame) else {
            return
        }

        switch firstMsg {
        case .listPorts(let startIndex, let reqCount, let matchPort, _):
            let ports = matchingPorts(template: matchPort, startIndex: startIndex, requestCount: reqCount)
            // Message 1: PortInfoRec[] + 20 zero trailer bytes.
            try? await conn.sendCOBSFrame(PPCControlMessage.encodePortInfoList(ports))
            // Message 2: 6-byte 'LRSP' + BE16 actualCount + 20 zero trailer bytes.
            try? await conn.sendCOBSFrame(
                PPCControlMessage.listPortsResponse(actualCount: UInt16(ports.count)).encode()
            )

        case .sessionStart(let userData, let srcPort, let dstPort, _, let userName):
            guard let targetApp = findApplication(matching: dstPort) else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.destPortNotFound.rawValue).encode()
                )
                return
            }

            // Mac OS 9.2.2 `nlib -20987` `FUN_100087ec @ 0x100088c8`:
            // Guest access is UNCONDITIONALLY rejected over TCP/IP (`eppc://`) with 'SREJ' code 6
            // (`guestNotAllowedErr = -932`), regardless of per-port authRequired!
            if userName.isEmpty {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.guestNotAllowed.rawValue).encode()
                )
                return
            }

            guard let storedPassword = passwordForUser(userName) else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.noUserName.rawValue).encode()
                )
                return
            }

            let challenge = PPCCrypto.randomChallenge()
            try? await conn.sendCOBSFrame(PPCControlMessage.authContinue(challenge: challenge).encode())

            guard let authReplyData = try? await conn.receiveCOBSFrame(),
                  let authReply = try? PPCControlMessage.decode(authReplyData),
                  case .authResponse(let clientEncrypted) = authReply else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.authFail.rawValue).encode()
                )
                return
            }

            guard let (expectedResponse, derivedKey) = try? PPCCrypto.eppcV0Auth(
                challenge: challenge,
                password: storedPassword
            ), PPCCrypto.constantTimeEqual(clientEncrypted, expectedResponse) else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.authFail.rawValue).encode()
                )
                return
            }

            // Optional application-level PPCReject(rejectInfo) -> 'UREJ'.
            if let rejectHandler = targetApp.sessionRejectHandler,
               let rejectInfo = await rejectHandler(srcPort, userData) {
                try? await conn.sendCOBSFrame(PPCControlMessage.userReject(rejectInfo: rejectInfo).encode())
                return
            }

            // Send 'SAPT' + BE32(0) + 20 zero trailer bytes BEFORE activating chained HMAC
            // (`nlib -20987` `FUN_10002c9c @ 0x10002d74`).
            try? await conn.sendCOBSFrame(PPCControlMessage.sessionAccept.encode())
            await conn.activateChainedHMAC(sessionKey: derivedKey)

            // 3. Authenticated PPCWrite/PPCRead session loop until peer closes TCP socket or MAC fails.
            while !Task.isCancelled {
                guard let frame = try? await conn.receiveCOBSFrame() else {
                    return
                }
                guard let block = try? PPCMessageBlock.decode(frame, more: false) else {
                    return
                }
                guard let event = try? AEDescCodec.decodePPCAppleEventPayload(block.data) else {
                    continue
                }
                recordEvent(appName: targetApp.portInfo.port.name, event: event, block: block)

                let reply = await dispatchVirtualAppleEvent(event, to: targetApp)
                if let encodedReply = try? AEDescCodec.encodeClassicPPCAppleEvent(
                    reply,
                    postingOptions: PPCConstants.postingReceiverIDIsSessionID
                ) {
                    let replyBlock = PPCMessageBlock(
                        blockCreator: reply.eventClass,
                        blockType: reply.eventID,
                        userData: 0,
                        more: false,
                        data: encodedReply
                    )
                    try? await conn.sendCOBSFrame(replyBlock.encode())
                }
            }

        default:
            return
        }
    }
}

/// Actor holding the ``EPPCResponder`` reference during `ServerBootstrap` channel initialization,
/// suspending any early-arriving connection until `set(_:)` completes.
private actor EPPCResponderBox {
    private var responder: EPPCResponder?
    private var failed = false
    private var waiters: [CheckedContinuation<EPPCResponder?, Never>] = []

    func set(_ value: EPPCResponder) {
        responder = value
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume(returning: value)
        }
    }

    func fail() {
        failed = true
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume(returning: nil)
        }
    }

    func get() async -> EPPCResponder? {
        if let responder { return responder }
        if failed { return nil }
        return await withCheckedContinuation { cont in
            if let responder {
                cont.resume(returning: responder)
            } else if failed {
                cont.resume(returning: nil)
            } else {
                waiters.append(cont)
            }
        }
    }
}

/// Per-connection framing state for ``EPPCResponder`` (COBS-ZPE + mandatory 20-byte trailer
/// + post-`'SAPT'` chained Mac OS 9 HMAC-SHA1).
private actor EPPCServerConnection {
    private let channel: any Channel
    private let queue: EPPCInboundQueue
    private var readBuffer = Data()
    private var sessionKey: Data?
    private var sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    private var recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)

    init(channel: any Channel, queue: EPPCInboundQueue) {
        self.channel = channel
        self.queue = queue
    }

    func activateChainedHMAC(sessionKey: Data) {
        self.sessionKey = sessionKey
        self.sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
        self.recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    }

    func writeRaw(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func readExact(_ count: Int) async throws -> Data {
        while readBuffer.count < count {
            guard let chunk = try await queue.next() else {
                throw PPCError.sessionClosed
            }
            readBuffer.append(chunk)
        }
        let result = Data(readBuffer.prefix(count))
        readBuffer.removeFirst(count)
        return result
    }

    func sendCOBSFrame(_ payload: Data) async throws {
        var wireBody = payload
        if let key = sessionKey {
            let mac = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: payload, previousDigest: sendChainMAC)
            sendChainMAC = mac
            wireBody.append(mac)
        } else {
            wireBody.append(contentsOf: repeatElement(UInt8(0), count: PPCConstants.eppcTrailerLength))
        }
        try await writeRaw(COBSZPE.encodeFrame(wireBody))
    }

    func receiveCOBSFrame() async throws -> Data {
        let rawEncoded = try await readUntilZeroDelimiter()
        let decoded = try COBSZPE.decode(rawEncoded)
        guard decoded.count >= PPCConstants.eppcTrailerLength else {
            throw sessionKey != nil
                ? PPCError.integrityCheckFailed
                : PPCError.truncated(
                    expected: PPCConstants.eppcTrailerLength,
                    available: decoded.count,
                    context: "EPPC mandatory 20-byte COBS frame trailer"
                )
        }
        let bodyCount = decoded.count - PPCConstants.eppcTrailerLength
        let body = Data(decoded.prefix(bodyCount))
        let trailer = Data(decoded.suffix(PPCConstants.eppcTrailerLength))

        if let key = sessionKey {
            let expected = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: body, previousDigest: recvChainMAC)
            guard PPCCrypto.constantTimeEqual(trailer, expected) else {
                throw PPCError.integrityCheckFailed
            }
            recvChainMAC = trailer
        }
        return body
    }

    func close() async {
        try? await channel.close().get()
    }

    private func readUntilZeroDelimiter() async throws -> Data {
        while true {
            if let zeroIdx = readBuffer.firstIndex(of: 0x00) {
                let frame = Data(readBuffer[..<zeroIdx])
                readBuffer.removeSubrange(readBuffer.startIndex...zeroIdx)
                return frame
            }
            guard let chunk = try await queue.next() else {
                throw PPCError.sessionClosed
            }
            readBuffer.append(chunk)
        }
    }
}
#endif
