// PPCResponder.swift
// PPCToolbox
//
// Lightweight in-memory Program Linking (`PPCToolBox`) responder over `ADSPListener`
// for virtual AppleTalk loopback testing and local simulation of Classic Mac OS 7–9
// scriptable applications (Finder, SimpleText, Script Editor).
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapters 3–8 & 11.
// - *Inside AppleTalk, Second Edition* (1990), Chapter 7 (NBP) & Chapter 12 (ADSP).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Logging

private let ppcResponderLogger = Logger(label: "com.codebutler.aftertalk.ppc.responder")

/// Handler callback invoked when a remote client sends an ``AppleEvent`` to a virtual
/// application hosted by ``PPCResponder``.
public typealias PPCAppleEventHandler = @Sendable (AppleEvent) async -> AppleEvent

/// Description of a virtual linkable Classic Mac OS application hosted by ``PPCResponder``.
public struct PPCVirtualApplication: Sendable {
    /// Advertised `PortInfoRec` (name, script, creator/type, `authRequired`).
    public let portInfo: PortInfoRec
    /// Optional `'aete'` scripting dictionary returned automatically on `GetAETE` (`'ascr'`/`'gdte'`).
    public let dictionary: AETEDictionary?
    /// Custom Apple Event handler; falls back to built-in default responses for `GetAETE`,
    /// Required Suite, and Finder Suite when `nil`.
    public let handler: PPCAppleEventHandler?

    public init(
        portInfo: PortInfoRec,
        dictionary: AETEDictionary? = nil,
        handler: PPCAppleEventHandler? = nil
    ) {
        self.portInfo = portInfo
        self.dictionary = dictionary
        self.handler = handler
    }
}

/// Built-in Classic Mac OS `'aete'` dictionary presets (Finder & SimpleText) useful for
/// loopback tests, mock responders, and GUI demonstration seeding.
public enum PPCBuiltinDictionaries {
    /// Realistic Classic Mac OS 9 Finder `'aete'` scripting dictionary covering Required,
    /// Core, and Finder suites (`oapp`, `odoc`, `quit`, `getd`, `rest`, `shut`, `slep`, `empt`).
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
/// Serves NBP `<hostName>:PPCToolBox@<zone>`, responds to `IPCListPorts` (`'LPRT'`),
/// authenticates `PPCStart` (`'SREQ'`) with Guest or Users & Groups DES challenge-response
/// (`'ACNT'` / `'ARSP'`), dispatches incoming Apple Events (`PPCWrite` `'PBLK'`) to the
/// targeted virtual application, and handles `GetAETE` (`'ascr'`/`'gdte'`) automatically.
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
        acceptLoopTask?.cancel()
        acceptLoopTask = nil
        for task in activeClientTasks.values {
            task.cancel()
        }
        activeClientTasks.removeAll()
        await listener.close()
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

    private func findApplication(matching port: PPCPortRec) -> PPCVirtualApplication? {
        applications.first { $0.portInfo.port.matches(template: port) }
            ?? applications.first { $0.portInfo.port.name.lowercased() == port.name.lowercased() }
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
            let payload = PPCControlMessage.encodePortInfoList(ports)
            try? await conn.send(payload, eom: true)
            try? await conn.flush()

        case .sessionStart(_, _, let dstPort, _, let userName):
            guard let targetApp = findApplication(matching: dstPort) else {
                try? await conn.send(PPCControlMessage.sessionReject(code: 2).encode(), eom: true)
                try? await conn.flush()
                return
            }

            // Perform authentication check per portInfo.authRequired and supplied userName.
            let isGuestRequest = userName.isEmpty
            if isGuestRequest {
                if targetApp.portInfo.authRequired || !allowGuest {
                    try? await conn.send(PPCControlMessage.userReject(code: 3).encode(), eom: true)
                    try? await conn.flush()
                    return
                }
            } else {
                guard let storedPassword = passwordForUser(userName) else {
                    try? await conn.send(PPCControlMessage.userReject(code: 3).encode(), eom: true)
                    try? await conn.flush()
                    return
                }
                let challenge = PPCCrypto.randomChallenge()
                try? await conn.send(PPCControlMessage.authContinue(challenge: challenge).encode(), eom: true)

                guard let authReplyData = try? await readADSPMessage(from: conn),
                      let authReply = try? PPCControlMessage.decode(authReplyData),
                      case .authResponse(let clientEncrypted) = authReply else {
                    try? await conn.send(PPCControlMessage.userReject(code: 4).encode(), eom: true)
                    try? await conn.flush()
                    return
                }

                let expected = (try? PPCCrypto.classicDESResponse(challenge: challenge, password: storedPassword)) ?? Data()
                guard PPCCrypto.constantTimeEqual(clientEncrypted, expected) else {
                    try? await conn.send(PPCControlMessage.userReject(code: 4).encode(), eom: true)
                    try? await conn.flush()
                    return
                }
            }

            let refNum = allocateSessionRefNum()
            try? await conn.send(PPCControlMessage.sessionAccept(sessionRefNum: refNum).encode(), eom: true)
            ppcResponderLogger.debug("Accepted PPC session \(refNum) for '\(targetApp.portInfo.port.name)'")

            // Enter session data loop handling 'PBLK' Apple Events until 'PEND' or EOF.
            await runSessionLoop(conn: conn, app: targetApp)

        default:
            return
        }
    }

    private func runSessionLoop(conn: ADSPConnection, app: PPCVirtualApplication) async {
        var assembled = Data()
        while !Task.isCancelled {
            guard let frame = try? await readADSPMessage(from: conn) else {
                return
            }
            if frame.count >= 4, let op = AEFourCC(data: Data(frame.prefix(4))), op == PPCConstants.opcodeSessionEnd {
                return
            }
            guard let block = try? PPCMessageBlock.decode(frame) else {
                return
            }
            assembled.append(block.data)
            if block.more {
                continue
            }

            let fullPayload = assembled
            assembled.removeAll(keepingCapacity: true)

            guard let event = try? AEDescCodec.decodeAppleEvent(fullPayload) else {
                continue
            }
            recordEvent(appName: app.portInfo.port.name, event: event)

            let reply = await dispatchAppleEvent(event, to: app)
            if let encodedReply = try? AEDescCodec.encodeFlattened(.appleEvent(reply)) {
                let replyBlock = PPCMessageBlock(
                    blockCreator: PPCConstants.appleEventBlockCreator,
                    blockType: PPCConstants.appleEventBlockType,
                    userData: UInt32(reply.returnID),
                    more: false,
                    data: encodedReply
                )
                try? await conn.send(replyBlock.encode(), eom: true)
            }
        }
    }

    private func dispatchAppleEvent(_ event: AppleEvent, to app: PPCVirtualApplication) async -> AppleEvent {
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

        // Built-in default replies for Required / Finder suites.
        switch (event.eventClass, event.eventID) {
        case (AEConstants.classRequired, AEConstants.eventOpenApplication),
             (AEConstants.classRequired, AEConstants.eventOpenDocuments),
             (AEConstants.classRequired, AEConstants.eventQuitApplication),
             (AEConstants.classFinder, AEConstants.eventRestart),
             (AEConstants.classFinder, AEConstants.eventShutDown),
             (AEConstants.classFinder, AEConstants.eventSleep),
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
}
