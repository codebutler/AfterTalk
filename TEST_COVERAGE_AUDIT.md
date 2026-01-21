# Test Coverage Audit Report

**Date:** 2026-01-20
**Auditor:** Claude (Opus 4.5)
**Codebase:** ClassicShare

## Executive Summary

The ClassicShare codebase has **91 Swift source files** with approximately **23,500 lines of code**. Current test coverage includes **9 test files** with approximately **153 tests**. While some core utilities are well-tested, there are significant coverage gaps in critical areas including authentication, protocol clients, and the WebDAV server.

## Current Test Coverage

### Well-Covered Components

| File | Tests | Coverage Quality |
|------|-------|------------------|
| `DataReaderTests.swift` | 53 | **Excellent** - All primitives, strings, navigation, errors |
| `AFPTypesTests.swift` | 33 | **Excellent** - Versions, dates, bitmaps, parsing |
| `DSISessionTests.swift` | 18 | **Good** - All commands, error cases |
| `AFPClientParsingTests.swift` | 14 | **Good** - File info, enumerate, FileDirParams |
| `MacRomanCodecTests.swift` | 12 | **Good** - Encoding, sanitization, path conversion |

### Lightly-Covered Components

| File | Tests | Notes |
|------|-------|-------|
| `AFPCommandsTests.swift` | 10 | Missing edge cases, error conditions |
| `AppleTalkPacketTests.swift` | 5 | Basic packet building only |
| `AppleTalkASPTests.swift` | 2 | Constants only, no client logic |
| `AFPServerTests.swift` | 6 | Integration tests, skipped without server |

---

## Critical Coverage Gaps

### Priority 1: Security-Critical (No Tests)

#### `RandNumAuth.swift` (ClassicShareFS/Protocol/Authentication/)
**Risk: HIGH** - Cryptographic authentication code

Missing tests:
- [ ] `encryptChallenge()` with known test vectors
- [ ] `preparePasswordKey()` with and without shift
- [ ] DES encryption correctness (software implementation for Linux)
- [ ] Two-way randnum session creation and verification
- [ ] Error handling for invalid challenges
- [ ] Edge cases: empty password, max-length password, special characters

```swift
// Example test needed:
func testEncryptChallenge_KnownVector() throws {
    let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
    let password = "password"
    let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)
    // Compare against known correct output
    XCTAssertEqual(result, expectedEncryptedData)
}

func testPreparePasswordKey_ShiftLeft() {
    // "password" = [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]
    // After LSL: [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]
}
```

---

### Priority 2: Core Protocol Implementation (No Tests)

#### `DataWriter.swift` (ClassicShareFS/Utilities/)
**Risk: MEDIUM** - Counterpart to well-tested DataReader

Missing tests:
- [ ] All primitive write methods (writeUInt8, writeUInt16, writeUInt32, writeUInt64)
- [ ] Signed integer writes (writeInt8, writeInt16, writeInt32, writeInt64)
- [ ] String writing (Pascal, MacRoman, null-terminated, fixed-length, UTF-8)
- [ ] Padding and alignment
- [ ] Big-endian byte extensions

```swift
// Example test needed:
func testWriteUInt16BigEndian() {
    var writer = DataWriter()
    writer.writeUInt16(0x1234)
    XCTAssertEqual(writer.build(), Data([0x12, 0x34]))
}

func testWritePascalString() {
    var writer = DataWriter()
    writer.writePascalString("Hello")
    XCTAssertEqual(writer.build(), Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F]))
}
```

#### `ASPClient.swift` (ClassicShareFS/Protocol/AppleTalk/)
**Risk: HIGH** - Core session protocol

Missing tests:
- [ ] `openSession()` request/response handling
- [ ] `sendCommand()` with various payloads
- [ ] `sendWrite()` and WriteContinue flow
- [ ] `sendTickle()` for keep-alive
- [ ] `closeSession()` cleanup
- [ ] Sequence number management
- [ ] Error handling for timeout, protocol errors
- [ ] Session state transitions

#### `ATPClient.swift` (ClassicShareFS/Protocol/AppleTalk/)
**Risk: HIGH** - Transaction protocol layer

Missing tests:
- [ ] `sendRequest()` with response waiting
- [ ] `sendRequestWithoutWait()` for async operations
- [ ] `sendResponse()` for WriteContinue replies
- [ ] Transaction ID management and wraparound
- [ ] Exactly-once vs at-least-once semantics
- [ ] Timeout handling
- [ ] `parseHeader()` validation

#### `AppleTalkPacketDispatcher.swift` (ClassicShareFS/Protocol/AppleTalk/)
**Risk: HIGH** - Packet routing and dispatch

Missing tests:
- [ ] Packet routing by socket
- [ ] Transaction response matching
- [ ] WriteContinue stream handling
- [ ] Background handler registration
- [ ] Concurrent access safety (actor isolation)

---

### Priority 3: File Format Handling (No Tests)

#### `HFSTypeCreator.swift` (ClassicShareFS/Utilities/)
**Risk: MEDIUM** - Classic Mac file metadata

Missing tests:
- [ ] `FourCharCode` initialization from string, bytes, data, UInt32
- [ ] `FourCharCode.stringValue` with non-printable characters
- [ ] `FinderInfo` parsing from 32-byte data
- [ ] `FinderInfo` serialization round-trip
- [ ] `FinderFlags` option set operations
- [ ] Label color get/set
- [ ] UTI mapping (both directions)
- [ ] Extension-to-type mapping

```swift
// Example test needed:
func testFourCharCodeFromString() {
    let code = FourCharCode("TEXT")
    XCTAssertEqual(code.value, 0x54455854)
    XCTAssertEqual(code.stringValue, "TEXT")
}

func testFinderInfoRoundTrip() {
    var info = FinderInfo()
    info.fileType = .text
    info.creator = .simpleText
    info.finderFlags = [.hasBeenInited]

    let data = info.data
    let parsed = FinderInfo(data: data)

    XCTAssertEqual(parsed.fileType, info.fileType)
    XCTAssertEqual(parsed.creator, info.creator)
}
```

#### `AppleDouble.swift` (Sources/WebDAVServer/)
**Risk: MEDIUM** - Resource fork compatibility

Missing tests:
- [ ] `parse()` with valid AppleDouble files
- [ ] `parse()` with invalid/corrupt data
- [ ] `build()` with FinderInfo only
- [ ] `build()` with FinderInfo + resource fork
- [ ] `calculatedSize()` accuracy
- [ ] Round-trip: build then parse

```swift
// Example test needed:
func testAppleDoubleRoundTrip() {
    let finderInfo = Data(count: 32)
    let resourceFork = Data([0x01, 0x02, 0x03])

    let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)
    let parsed = AppleDouble.parse(built)

    XCTAssertEqual(parsed?.finderInfo, finderInfo)
    XCTAssertEqual(parsed?.resourceFork, resourceFork)
}
```

---

### Priority 4: WebDAV Server (No Tests)

#### `WebDAVServer/` (6 files, 0 tests)
**Risk: MEDIUM** - Entire subsystem untested

Files needing tests:
- `WebDAVServer.swift` - Server lifecycle, configuration
- `WebDAVHandler.swift` - HTTP method handling (GET, PUT, PROPFIND, etc.)
- `AFPWebDAVBackend.swift` - AFP-to-WebDAV translation
- `WebDAVBackend.swift` - Backend protocol
- `WebDAVPath.swift` - Path parsing and manipulation

Suggested test approach:
1. Unit tests for path handling and XML generation
2. Mock backend for handler testing
3. Integration tests with in-memory backend

---

### Priority 5: AppleTalk Networking (No Tests)

#### `AppleTalkAddress.swift` (Shared/AppleTalkCore/)
Missing tests:
- [ ] Address parsing from string ("net.node.socket")
- [ ] Address formatting
- [ ] Broadcast address handling
- [ ] Equality and hashing

#### `AppleTalkStack.swift` (Shared/AppleTalkCore/)
Missing tests:
- [ ] Stack initialization
- [ ] Socket allocation
- [ ] Packet send/receive coordination

#### `BPFDevice.swift` / `AFPacketDevice.swift` (Shared/AppleTalkCore/)
**Note:** Platform-specific, may require mocking

---

### Priority 6: Server-Side Code (No Tests)

#### AFP Server Implementation (Sources/ClassicShareCLI/AFPServer/)
- `AFPSessionHandler.swift` (55KB) - Largest file, complex session handling
- `ASPServer.swift` (37KB) - Server-side ASP
- `AFPServerCore.swift` - Core server logic
- `AFPServerVolume.swift` - Volume management
- `NBPService.swift` - Name registration

**Recommendation:** These need integration tests with mock clients.

---

### Priority 7: CLI and Utilities (Low Priority)

These are harder to unit test but could benefit from targeted tests:

- `FileTypeDetector.swift` - MIME type detection
- `AppleTalkAddressParser.swift` - CLI argument parsing
- `MetadataPreserver.swift` - xattr handling
- `MacRomanParsing.swift` - Binary protocol parsing (MacRoman-specific)

---

## Recommendations

### Immediate Actions

1. **Add DataWriterTests.swift** - Mirror the existing DataReaderTests
2. **Add RandNumAuthTests.swift** - Critical for security
3. **Add HFSTypeCreatorTests.swift** - Important for file compatibility
4. **Add AppleDoubleTests.swift** - WebDAV correctness

### Short-Term

5. **Add ASPClientTests.swift** - Mock dispatcher for unit testing
6. **Add ATPClientTests.swift** - Protocol correctness
7. **Expand AFPCommandsTests.swift** - More edge cases

### Medium-Term

8. **Add WebDAV test suite** - Handler and path tests
9. **Add AppleTalkAddressTests.swift** - Basic type tests
10. **Add mock-based integration tests** for protocol stack

### Test Infrastructure Improvements

- Create mock implementations of `AppleTalkPacketDispatcher` for isolated testing
- Add test fixtures for common AFP packet formats
- Consider property-based testing for binary format handling
- Add CI enforcement for test coverage metrics

---

## Coverage Metrics Summary

| Category | Files | Tested Files | Coverage |
|----------|-------|--------------|----------|
| Utilities | 5 | 2 | 40% |
| Protocol/AFP | 5 | 3 (partial) | 30% |
| Protocol/AppleTalk | 6 | 1 (minimal) | 10% |
| Protocol/DSI | 1 | 1 | 100% |
| Protocol/Auth | 1 | 0 | 0% |
| WebDAV | 6 | 0 | 0% |
| AppleTalkCore | 11 | 0 | 0% |
| AFP Server | 6 | 0 | 0% |
| CLI | 15 | 0 | 0% |

**Overall estimated line coverage:** ~15-20%

---

## Files Requiring Tests (Sorted by Priority)

### Critical (Security/Correctness)
1. `RandNumAuth.swift`
2. `ASPClient.swift`
3. `ATPClient.swift`
4. `AppleTalkPacketDispatcher.swift`

### High (Core Functionality)
5. `DataWriter.swift`
6. `HFSTypeCreator.swift`
7. `AppleDouble.swift`
8. `AFPClient.swift` (logic tests, not just parsing)

### Medium (Completeness)
9. `WebDAVHandler.swift`
10. `WebDAVPath.swift`
11. `AppleTalkAddress.swift`
12. `MacRomanParsing.swift`
13. `AFPErrors.swift`

### Lower (Nice to Have)
14. `FileTypeDetector.swift`
15. `AppleTalkAddressParser.swift`
16. Server-side components (require integration test infrastructure)
