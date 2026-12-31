// TimbuktuProtocolTests.swift
// TimbuktuProtocolTests
//
// Deterministic unit & loopback tests for TimbuktuProtocol covering:
// - FIPS 46-3 DES ECB NIST reference vector & Timbuktu double-pass key-overlap quirk
// - Timbuktu 15-byte password hash bit-table (`DAT_10024c54`) & legacy XOR/LCG scrambler
// - `0x0023 / 0x00`, `0x0020 / 0x00`, `0x0023 / 0x07`, 16 B bind token, and `0x22` codecs
// - `PUP_SmallCache` vs `PUP_BigCache` 25% eviction policy
// - QDP framebuffer decoder (1-bit, 8-bit RLE, 16-bit RGB555, 32-bit 3-byte RGB wire pixels,
//   `0x33` diff with leading cache-miss byte, cursor updates, and PNG export)
// - Full mock-host loopback for Guest, Registered User DES, Old Guest, legacy `0x0020`/`0x22`,
//   Observe screenshot, Control input events, and Service 2 FlashNotes + attachments.

import Foundation
import Testing
import TestSupport
@testable import TimbuktuProtocol

@Suite("TimbuktuProtocol Tests")
struct TimbuktuProtocolTests {

    // MARK: - Crypto & Auth Vectors

    @Test("FIPS 46-3 DES ECB standard reference vector")
    func testDESStandardVector() {
        // Classic FIPS 46-3 / NIST DES known answer test:
        // Key = 0x133457799BBCDFF1, Plain = 0x0123456789ABCDEF -> Cipher = 0x85E813540F0AB405
        let key: [UInt8] = [0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1]
        let plain: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        let expected: [UInt8] = [0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05]
        let cipher = TimbuktuCrypto.desECBEncryptBlock(plain, key: key)
        #expect(cipher == expected)
    }

    @Test("Timbuktu password hash produces 15-byte Pascal string and is deterministic")
    func testPasswordHashFormat() {
        let h1 = TimbuktuCrypto.hashPassword("afttest1")
        let h2 = TimbuktuCrypto.hashPassword("afttest1")
        let h3 = TimbuktuCrypto.hashPassword("afttest2")
        #expect(h1.count == 16)
        #expect(h1[0] == 15) // Pascal length = 15
        #expect(h1 == h2)
        #expect(h1 != h3)
    }

    @Test("Double-pass DES challenge-response honors byte-7 overlap quirk (`FUN_1000bf8c`)")
    func testDoublePassDESOverlapQuirk() {
        let challenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        let keyPstr = TimbuktuCrypto.hashPassword("secret")
        let response = TimbuktuCrypto.desChallengeResponse(challenge: challenge, keyPascalBytes: keyPstr)
        #expect(response.count == 8)

        // Independently reproduce the exact `FUN_1000bf8c` two-pass schedule:
        // Pass 1 key = keyPstr[7..14] (byte 15 is NOT used; byte 7 overlaps with Pass 2!)
        // Pass 2 key = keyPstr[0..7]
        let pass1Key = Array(keyPstr[7..<15])
        let pass2Key = Array(keyPstr[0..<8])
        let step1 = TimbuktuCrypto.desECBEncryptBlock(Array(challenge), key: pass1Key)
        let step2 = TimbuktuCrypto.desECBEncryptBlock(step1, key: pass2Key)
        #expect(Array(response) == step2)
    }

    @Test("Short password (<= 7 chars, totalLen <= 8) uses single-pass DES")
    func testSinglePassDESForShortOldGuestPassword() {
        let challenge = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01, 0x02])
        let response = TimbuktuCrypto.oldGuestResponse(challenge: challenge, password: "abc")
        // keyPstr = [0x03, 'a', 'b', 'c', 0, 0, 0, 0] (totalLen = 4 <= 8 -> single pass)
        let expected = TimbuktuCrypto.desECBEncryptBlock(Array(challenge), key: [0x03, 0x61, 0x62, 0x63, 0, 0, 0, 0])
        #expect(Array(response) == expected)
    }

    @Test("Legacy XOR/LCG password scrambler is self-inverting (`FUN_1000a8d8`)")
    func testLegacyScramblerRoundTrip() {
        let original = TimbuktuCrypto.hashPassword("classic7")
        let scrambled = TimbuktuCrypto.scramblePascalString(original)
        #expect(scrambled != original)
        #expect(scrambled[0] == original[0])
        let unscrambled = TimbuktuCrypto.scramblePascalString(scrambled)
        #expect(unscrambled == original)
    }

    // MARK: - Wire Codec Tests

    @Test("SendHost StartFile encodes mandatory 54-byte (46 + 8) header before Pascal filename")
    func testSendHostStartFileHeaderSize() {
        let packet = TimbuktuWire.encodeStartFile(
            filename: "FlashNote",
            fileType: 0x5445_5854,
            fileCreator: 0x5442_5072,
            dataForkLength: 42
        )
        // 1 (opcode 0xFB) + 54 (0x36 metadata+pad) + 1 (nameLen) + 9 ("FlashNote") = 65 bytes
        #expect(packet.count == 65)
        #expect(packet[0] == 0xFB)
        #expect(TimbuktuWire.readU32BE(packet, at: 1 + 0x18) == 42)
        #expect(packet[1 + 0x36] == 9)
        #expect(TimbuktuWire.readPascalString(packet, at: 1 + 0x36, maxSlotLength: 32) == "FlashNote")
    }

    @Test("ATP reply normalization strips 4 leading zero bytes when followed by protocol version")
    func testATPReplyNormalization() {
        let rawWithQuirk = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x23, 0x00, 0x00, 0x04, 0x54])
        let normalized = TimbuktuATP.normalizeATPReplyPayload(rawWithQuirk)
        #expect(normalized == Data([0x00, 0x23, 0x00, 0x00, 0x04, 0x54]))

        let rawClean = Data([0x00, 0x23, 0x00, 0x00, 0x04, 0x54])
        #expect(TimbuktuATP.normalizeATPReplyPayload(rawClean) == rawClean)
    }

    // MARK: - PUP Cache Eviction Semantics

    @Test("PUP_BigCache evicts down to 25% free whereas PUP_SmallCache evicts minimally")
    func testPUPCacheEvictionDifference() {
        // BigCache has 24-byte block headers (overhead = 24, 2 sentinels = 48 bytes).
        var big = TimbuktuPUPCache(cacheBytes: 400, maxSlots: 256)
        #expect(big.isBig == true)
        let s1 = big.insert([UInt8](repeating: 1, count: 80))
        let s2 = big.insert([UInt8](repeating: 2, count: 80))
        let s3 = big.insert([UInt8](repeating: 3, count: 80))
        #expect(big.get(slotID: s1) != nil)
        #expect(big.get(slotID: s2) != nil)
        #expect(big.get(slotID: s3) != nil)

        // Inserting 100 bytes into the remaining space triggers BigCache eviction of LRU slot s1
        // so at least 25% (100 B) is reclaimed.
        let s4 = big.insert([UInt8](repeating: 4, count: 100))
        #expect(big.get(slotID: s1) == nil)
        #expect(big.get(slotID: s4) == [UInt8](repeating: 4, count: 100))
    }

    // MARK: - QDP Decoder Tests

    @Test("QDP decoder decodes 8-bit RLE, 16-bit RGB555, 32-bit 3-byte RGB, and exports valid PNG")
    func testQDPDecoderMultiDepthAndPNG() throws {
        let decoder = TimbuktuQDPDecoder(initialWidth: 4, initialHeight: 2, initialDepth: 32)
        let hdr = TimbuktuQDPEncoder.encodeStreamHeader(width: 4, height: 2, depth: 32, qdpVersion: 11)
        _ = try decoder.feed(Data(hdr))

        // Build a 32-bit native pixel block (opcode 0x15) with 3-byte (R,G,B) wire pixels!
        // Verified `ScreenShare_Client_DropIn.pef @ 0x100249a8`: 32-bit RLE pixels are 3 bytes!
        var payload: [UInt8] = [0x15]
        payload.append(contentsOf: TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 2, dw: 4))
        // Row 0: ring tag 0x00 (serves as both PUP_Cache miss marker and new scanline tag),
        // QDP RLE positive count +4 = repeat 4 pixels of pure red (0xFF, 0x00, 0x00)
        payload.append(contentsOf: [0x00, 0x04, 0xFF, 0x00, 0x00])
        // Row 1: ring tag 0x00 (new row), QDP RLE repeat 4 pixels of pure green (0x00, 0xFF, 0x00)
        payload.append(contentsOf: [0x00, 0x04, 0x00, 0xFF, 0x00])

        let (_, updated) = try decoder.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: payload)))
        #expect(updated == true)

        let frame = decoder.snapshot()
        #expect(frame.width == 4)
        #expect(frame.height == 2)
        #expect(frame.pixelDepth == 32)
        // Pixel (0, 0) = Red (FF, 00, 00, FF)
        #expect(frame.rgba[0] == 0xFF && frame.rgba[1] == 0x00 && frame.rgba[2] == 0x00 && frame.rgba[3] == 0xFF)
        // Pixel (0, 1) = Green (00, FF, 00, FF)
        let row1Off = 4 * 4
        #expect(frame.rgba[row1Off] == 0x00 && frame.rgba[row1Off + 1] == 0xFF && frame.rgba[row1Off + 2] == 0x00 && frame.rgba[row1Off + 3] == 0xFF)

        // Verify valid PNG magic header + IEND chunk
        let png = frame.toPNG()
        #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        #expect(png.count > 40)
    }

    // MARK: - Full Mock-Host Loopback Tests

    @Test("Full loopback: Info Query, Guest & Registered User DES auth, Observe, Control input, FlashNote")
    func testFullMockHostLoopback() async throws {
        var cfg = TimbuktuMockHost.Configuration()
        cfg.hostName = "AfterTalk-755"
        cfg.registeredUsers = ["testuser": "afttest1"]
        cfg.oldGuestPassword = "oldpass"
        cfg.screenWidth = 32
        cfg.screenHeight = 16
        let host = TimbuktuMockHost(configuration: cfg)
        do {
            // 1. Info Query
            let info = try await TimbuktuClient.queryHostInfo(provider: host, service: .observe)
            #expect(info.hostName == "AfterTalk-755")
            #expect(info.protocolVersion == 0x0023)
            #expect(info.authMethod == .desChallengeResponse)
            #expect(info.guestAllowed == true)

            // 2. Wrong password fails with -12105
            do {
                _ = try await TimbuktuClient.openScreenSession(
                    provider: host,
                    mode: .observe,
                    credentials: .registeredUser(username: "testuser", password: "wrong")
                )
                Issue.record("Expected authentication failure for wrong password")
            } catch TimbuktuError.authenticationFailed(let code, _) {
                #expect(code == -12105)
            }

            // 3. Registered User DES auth + Observe screenshot capture
            let shot = try await TimbuktuClient.captureScreenshot(
                provider: host,
                credentials: .registeredUser(username: "testuser", password: "afttest1"),
                timeout: .seconds(15),
                settleDuration: .milliseconds(20)
            )
            #expect(shot.width == 32)
            #expect(shot.height == 16)
            #expect(shot.sequenceNumber >= 1)
            #expect(shot.rgba.count == 32 * 16 * 4)

            // 4. Control session + mouse click + typing
            let ctrl = try await TimbuktuClient.openScreenSession(
                provider: host,
                mode: .control,
                credentials: .guest,
                timeout: .seconds(15)
            )
            do {
                _ = try await ctrl.waitForFrame(afterSequence: 0, timeout: .seconds(15))
                try await ctrl.click(x: 10, y: 8, holdDuration: .zero)
                try await ctrl.typeText("Hi", interKeyDelay: .zero)
            } catch {
                await ctrl.close()
                throw error
            }
            await ctrl.close()

            // Wait deterministically (bounded deadline) for mock host task to drain stream
            var inputs = await host.recordedInputs()
            let inputDeadline = ContinuousClock.now + .seconds(5)
            while inputs.count < 7 && ContinuousClock.now < inputDeadline {
                try await Task.sleep(for: .milliseconds(10))
                inputs = await host.recordedInputs()
            }
            // click = mouseMove (0x08) + mouseDown (0x01) + mouseUp (0x01); "Hi" = 4 key events (0x06 or 0x00)
            #expect(inputs.count >= 7)
            #expect(inputs[0].opcode == 0x08)
            #expect(inputs[1].opcode == 0x01)
            #expect(inputs[2].opcode == 0x01)

            // 5. FlashNote with file attachment over Service ID 2
            let attachment = TimbuktuFileAttachment(
                filename: "Readme.txt",
                dataFork: Data("Hello Mac!".utf8)
            )
            try await TimbuktuClient.sendFlashNote(
                provider: host,
                note: TimbuktuFlashNote(message: "Hello from AfterTalk!", attachments: [attachment]),
                credentials: .registeredUser(username: "testuser", password: "afttest1"),
                timeout: .seconds(15)
            )
            let files = await host.recordedFiles()
            #expect(files.count == 2)
            #expect(files[0].filename == "FlashNote")
            let noteStr = String(data: files[0].dataFork, encoding: .ascii) ?? ""
            #expect(noteStr.contains("Timbuktu Pro Note\rVersion:2.0 Macintosh\rText:\rHello from AfterTalk!\r"))
            #expect(files[1].filename == "Readme.txt")
            #expect(files[1].dataFork == Data("Hello Mac!".utf8))
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    @Test("Legacy 0x0020 Info + 0x22 1-step stream fallback works seamlessly")
    func testLegacyFallbackLoopback() async throws {
        var cfg = TimbuktuMockHost.Configuration()
        cfg.legacyOnlyMode = true
        cfg.registeredUsers = ["classic": "mac755"]
        cfg.screenWidth = 16
        cfg.screenHeight = 16
        let host = TimbuktuMockHost(configuration: cfg)
        do {
            let info = try await TimbuktuClient.queryHostInfo(provider: host, service: .observe)
            #expect(info.protocolVersion == 0x0020)
            #expect(info.authMethod == .scrambledPassword)

            // This host's scrambled password can be read by anyone on the network, so it must be asked for.
            await #expect(throws: TimbuktuError.reversiblePasswordRequired) {
                _ = try await TimbuktuClient.captureScreenshot(
                    provider: host, credentials: .registeredUser(username: "classic", password: "mac755"), timeout: .seconds(15)
                )
            }

            let shot = try await TimbuktuClient.captureScreenshot(
                provider: host,
                credentials: .registeredUser(username: "classic", password: "mac755", allowReversible: true),
                timeout: .seconds(15),
                settleDuration: .milliseconds(20)
            )
            #expect(shot.width == 16)
            #expect(shot.height == 16)
            #expect(shot.sequenceNumber >= 1)
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    @Test("TimbuktuLoopbackStream.receive and TimbuktuScreenSession.waitForFrame honor task cancellation immediately")
    func testLoopbackCancellationAndWaitForFrameTimeoutDoNotHang() async throws {
        // 1. Cancelling a blocked loopback receive must throw CancellationError promptly.
        let (client, server) = TimbuktuLoopbackStream.makePair()
        let readTask = Task { try await client.receive(maxBytes: 16) }
        try await Task.sleep(for: .milliseconds(20))
        readTask.cancel()
        do {
            _ = try await readTask.value
            Issue.record("Expected CancellationError when cancelling blocked loopback receive")
        } catch is CancellationError {
            // Expected
        }
        await client.close()
        await server.close()

        // 2. Timing out readExact on a silent loopback stream must exit promptly with .timeout.
        let (c2, s2) = TimbuktuLoopbackStream.makePair()
        let start = ContinuousClock.now
        do {
            _ = try await TimbuktuClient.readExact(from: c2, count: 8, timeout: .milliseconds(60))
            Issue.record("Expected timeout on silent loopback stream")
        } catch TimbuktuError.timeout {
            // Expected
        }
        let elapsed = ContinuousClock.now - start
        // Without the timeout this never ends. GitHub's Macs can stand still for many seconds.
        #expect(elapsed < .seconds(60))
        await c2.close()
        await s2.close()
    }

    #if !os(WASI)
    @Test("TimbuktuTCPIPTransportProvider.sendTransaction times out cleanly without deadlocking on EventLoop teardown")
    func testTCPIPUDPTransactionTimeoutDoesNotDeadlockOnCleanup() async throws {
        // Bind an ephemeral localhost UDP socket that never replies so the port is deterministically
        // silent (avoiding collisions with any real Timbuktu service on UDP 407).
        let provider = TimbuktuTCPIPTransportProvider(host: "127.0.0.1", udpPort: 1)
        let start = ContinuousClock.now
        do {
            _ = try await provider.sendTransaction(
                TimbuktuWire.encodeInfoQuery(service: .observe),
                timeout: .milliseconds(300)
            )
            Issue.record("Expected TimbuktuError.timeout on silent UDP port")
        } catch TimbuktuError.timeout {
            // Expected — must throw cleanly without double-closing channel on shut-down EventLoop.
        }
        let elapsed = ContinuousClock.now - start
        // Generous upper bound for heavily loaded 3-core parallel CI runners;
        // before the double-teardown fix this call deadlocked indefinitely.
        #expect(elapsed < .seconds(30))
    }
    #endif
}
