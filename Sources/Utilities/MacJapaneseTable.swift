// MacJapaneseTable.swift
// Utilities
//
// Compact, pure-Swift, WASI-safe Shift-JIS / MacJapanese (smJapanese = 1, JIS X 0208 + CP932)
// 2-byte character lookup table.
//
// References:
// - *Inside Macintosh: Text* / Script Manager `smJapanese = 1` (`smKanji`)
// - *Inside AppleTalk, Second Edition* (1990), Ch. 13 (AFP filename bytes)
// - JIS X 0208 / Shift-JIS lead bytes `0x81...0x9F`, `0xE0...0xFC` and trail bytes `0x40...0x7E`, `0x80...0xFC`.
//
// Storage format:
// Stored as a single RLE-zero + Base64 `StaticString` (~25.7 KB in `.rodata`) and decoded
// lazily on first Shift-JIS use into a 11,280-entry `[UInt16]` forward table and a sorted
// `[UInt32]` reverse table (`(unicode << 16) | sjis`) searched in O(log N) time.
// Eliminating a 11,280-element Swift array literal and `Dictionary<UInt16, UInt16>` saves
// ~400–600 KB of LLVM init/metadata code in `AfterTalkEmbed.wasm`.

/// Compact Shift-JIS / MacJapanese double-byte lookup table (`UInt16` BMP scalar; `0` = unmapped).
internal enum MacJapaneseTable {
    static let trailCount = 188
    static let totalEntries = 60 * trailCount // 11,280

    /// Map a Shift-JIS lead byte (`0x81...0x9F` or `0xE0...0xFC`) to a compact index `0..<60`.
    @inline(__always)
    static func leadIndex(_ byte: UInt8) -> Int? {
        if byte >= 0x81 && byte <= 0x9F {
            return Int(byte - 0x81)
        }
        if byte >= 0xE0 && byte <= 0xFC {
            return 31 + Int(byte - 0xE0)
        }
        return nil
    }

    /// Map a Shift-JIS trail byte (`0x40...0x7E` or `0x80...0xFC`) to a compact index `0..<188`.
    @inline(__always)
    static func trailIndex(_ byte: UInt8) -> Int? {
        if byte >= 0x40 && byte <= 0x7E {
            return Int(byte - 0x40)
        }
        if byte >= 0x80 && byte <= 0xFC {
            return 63 + Int(byte - 0x80)
        }
        return nil
    }

    /// Recover `(leadByte, trailByte)` from a flat `shiftJISToUnicode` index `0..<11280`.
    @inline(__always)
    static func shiftJISBytes(forTableIndex idx: Int) -> (UInt8, UInt8) {
        let li = idx / trailCount
        let ti = idx % trailCount
        let lead: UInt8 = li < 31 ? UInt8(0x81 + li) : UInt8(0xE0 + (li - 31))
        let trail: UInt8 = ti < 63 ? UInt8(0x40 + ti) : UInt8(0x80 + (ti - 63))
        return (lead, trail)
    }

    /// Lazily decoded forward Shift-JIS 2-byte -> Unicode BMP scalar table (`0` = unmapped).
    static let shiftJISToUnicode: [UInt16] = decodePackedTable()

    /// Lazily built sorted reverse lookup entries: `(UInt32(unicodeBMP) << 16) | UInt32(sjisPair)`.
    ///
    /// Using binary search over a flat sorted `[UInt32]` avoids emitting a `Dictionary<UInt16, UInt16>`
    /// generic specialization in `AfterTalkEmbed.wasm` while keeping lookups at <= 14 comparisons.
    private static let sortedUnicodeToShiftJIS: [UInt32] = {
        let forward = shiftJISToUnicode
        var entries: [UInt32] = []
        entries.reserveCapacity(9700)
        for idx in 0..<forward.count {
            let scalar = forward[idx]
            guard scalar != 0 else { continue }
            let (lead, trail) = shiftJISBytes(forTableIndex: idx)
            let pair = (UInt32(lead) << 8) | UInt32(trail)
            entries.append((UInt32(scalar) << 16) | pair)
        }
        // Sort by `(unicode, tableIndex/sjisPair)` and keep the first canonical Shift-JIS mapping
        // for any duplicate Unicode scalar (matching forward-scan first-wins order).
        entries.sort()
        var unique: [UInt32] = []
        unique.reserveCapacity(entries.count)
        var lastScalar: UInt32 = UInt32.max
        for entry in entries {
            let scalar = entry >> 16
            if scalar != lastScalar {
                unique.append(entry)
                lastScalar = scalar
            }
        }
        return unique
    }()

    /// Look up the canonical 2-byte Shift-JIS code `(lead << 8) | trail` for a Unicode BMP scalar.
    static func lookupShiftJIS(forUnicode scalar: UInt16) -> UInt16? {
        let table = sortedUnicodeToShiftJIS
        let target = UInt32(scalar)
        var lo = 0
        var hi = table.count
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            let key = table[mid] >> 16
            if key == target {
                return UInt16(truncatingIfNeeded: table[mid] & 0xFFFF)
            } else if key < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return nil
    }

    // MARK: - Compact Base64 + RLE-Zero Decoder

    /// Decode `packedBase64` (standard Base64 with line breaks) into raw RLE-zero bytes and
    /// expand into the 11,280-entry `[UInt16]` forward table.
    private static func decodePackedTable() -> [UInt16] {
        // Step 1: Decode Base64 directly from immortal UTF-8 string bytes without Foundation.
        var raw: [UInt8] = []
        raw.reserveCapacity(19_400)
        var acc: UInt32 = 0
        var bits = 0
        for byte in packedBase64.utf8 {
            let sextet: UInt32
            if byte >= 0x41 && byte <= 0x5A {
                sextet = UInt32(byte - 0x41) // 'A'...'Z' -> 0...25
            } else if byte >= 0x61 && byte <= 0x7A {
                sextet = UInt32(byte - 0x61 + 26) // 'a'...'z' -> 26...51
            } else if byte >= 0x30 && byte <= 0x39 {
                sextet = UInt32(byte - 0x30 + 52) // '0'...'9' -> 52...61
            } else if byte == 0x2B {
                sextet = 62 // '+'
            } else if byte == 0x2F {
                sextet = 63 // '/'
            } else {
                // Skip '=' padding and newline breaks.
                continue
            }
            acc = (acc << 6) | sextet
            bits += 6
            if bits >= 8 {
                bits -= 8
                raw.append(UInt8(truncatingIfNeeded: acc >> bits))
                acc &= (1 << bits) - 1
            }
        }

        // Step 2: Expand big-endian UInt16 stream where `0x0000` is followed by a UInt16 zero-run length.
        var table: [UInt16] = []
        table.reserveCapacity(totalEntries)
        var pos = 0
        while pos + 1 < raw.count {
            let val = (UInt16(raw[pos]) << 8) | UInt16(raw[pos + 1])
            pos += 2
            if val == 0 {
                guard pos + 1 < raw.count else { break }
                let runLen = Int((UInt16(raw[pos]) << 8) | UInt16(raw[pos + 1]))
                pos += 2
                for _ in 0..<runLen {
                    table.append(0)
                }
            } else {
                table.append(val)
            }
        }
        return table
    }

    /// RLE-zero + Base64 packed JIS X 0208 + CP932 forward Shift-JIS table (11,280 entries, 9,604 mapped).
    private static let packedBase64: String = """
MAAwATAC/wz/DjD7/xr/G/8f/wEwmzCcALT/QACo/z7/4/8/MP0w/jCdMJ4wA07dMAUwBjAHMPwgFSAQ/w//PDAcIBb/XCAmICUgGCAZIBwgHf8I/wkwFDAV
/zv/Pf9b/10wCDAJMAowCzAMMA0wDjAPMBAwEf8LIhIAsQDXAPf/HSJg/xz/HiJmImciHiI0JkImQACwIDIgMyED/+X/BACiAKP/Bf8D/wb/Cv8gAKcmBiYF
JcslzyXOJcclxiWhJaAlsyWyJb0lvCA7MBIhkiGQIZEhkzATAAAACyIIIgsihiKHIoIigyIqIikAAAAIIiciKACsIdIh1CIAIgMAAAALIiAipSMSIgIiByJh
IlIiaiJrIhoiPSIdIjUiKyIsAAAAByErIDAmbyZtJmogICAhALYAAAAEJe8AAAAP/xD/Ef8S/xP/FP8V/xb/F/8Y/xkAAAAH/yH/Iv8j/yT/Jf8m/yf/KP8p
/yr/K/8s/y3/Lv8v/zD/Mf8y/zP/NP81/zb/N/84/zn/OgAAAAb/Qf9C/0P/RP9F/0b/R/9I/0n/Sv9L/0z/Tf9O/0//UP9R/1L/U/9U/1X/Vv9X/1j/Wf9a
AAAABDBBMEIwQzBEMEUwRjBHMEgwSTBKMEswTDBNME4wTzBQMFEwUjBTMFQwVTBWMFcwWDBZMFowWzBcMF0wXjBfMGAwYTBiMGMwZDBlMGYwZzBoMGkwajBr
MGwwbTBuMG8wcDBxMHIwczB0MHUwdjB3MHgweTB6MHswfDB9MH4wfzCAMIEwgjCDMIQwhTCGMIcwiDCJMIowizCMMI0wjjCPMJAwkTCSMJMAAAALMKEwojCj
MKQwpTCmMKcwqDCpMKowqzCsMK0wrjCvMLAwsTCyMLMwtDC1MLYwtzC4MLkwujC7MLwwvTC+ML8wwDDBMMIwwzDEMMUwxjDHMMgwyTDKMMswzDDNMM4wzzDQ
MNEw0jDTMNQw1TDWMNcw2DDZMNow2zDcMN0w3jDfMOAw4TDiMOMw5DDlMOYw5zDoMOkw6jDrMOww7TDuMO8w8DDxMPIw8zD0MPUw9gAAAAgDkQOSA5MDlAOV
A5YDlwOYA5kDmgObA5wDnQOeA58DoAOhA6MDpAOlA6YDpwOoA6kAAAAIA7EDsgOzA7QDtQO2A7cDuAO5A7oDuwO8A70DvgO/A8ADwQPDA8QDxQPGA8cDyAPJ
AAAAJgQQBBEEEgQTBBQEFQQBBBYEFwQYBBkEGgQbBBwEHQQeBB8EIAQhBCIEIwQkBCUEJgQnBCgEKQQqBCsELAQtBC4ELwAAAA8EMAQxBDIEMwQ0BDUEUQQ2
BDcEOAQ5BDoEOwQ8BD0EPgQ/BEAEQQRCBEMERARFBEYERwRIBEkESgRLBEwETQROBE8AAAANJQAlAiUMJRAlGCUUJRwlLCUkJTQlPCUBJQMlDyUTJRslFyUj
JTMlKyU7JUslICUvJSglNyU/JR0lMCUlJTglQgAAAbYkYCRhJGIkYyRkJGUkZiRnJGgkaSRqJGskbCRtJG4kbyRwJHEkciRzIWAhYSFiIWMhZCFlIWYhZyFo
IWkAAAABM0kzFDMiM00zGDMnMwMzNjNRM1czDTMmMyMzKzNKMzsznDOdM54zjjOPM8QzoQAAAAgzezAdMB8hFjPNISEypDKlMqYypzKoMjEyMjI5M34zfTN8
IlIiYSIrIi4iESIaIqUiICIfIr8iNSIpIioAAAC+TpxVFloDlj9UwGEbYyhZ9pAihHWDHHpQYKpj4W4lZe2EZoKmm/Vok1cnZaFicVubWdCGe5j0fWJ9vpuO
YhZ8n4i3W4letWMJZpdoSJXHl41nT07lTwpPTU+dUElW8lk3WdRaAVwJYN9hD2FwZhNpBXC6dU91cHn7fa1974DDhA6IY4sCkFWQelM7TpVOpVffgLKQwXjv
TgBY8W6ikDh6MoMogoucL1FBU3BUvVThVuBZ+18VmPJt64DkhS2WYpZwlqCX+1QLU/Nbh3DPf72PwpboU2+dXHq6ThF4k4H8biZWGFUEax2FGpw7WeVTqW1m
dNyVj1ZCTpGQS5byg0+ZDFPhVbZbMF9xZiBm82gEbDhs820pdFt2yHpOmDSC8YhbimCS7W2ydat2ypnFYKaLAY2KlbJpjlOtUYZXElgwWURbtF72YChjqWP0
bL9vFHCOcRRxWXHVcz9+AYJ2gtGFl5BgkludG1hpZbxsWnUlUflZLlllX4Bf3GK8ZfpqKmsna7Rzi3/BiVadLJ0OnsRcoWyWg3tRBFxLYbaBxmh2cmFOWU/6
U3hgaW4pek+X804LUxZO7k9VTz1PoU9zUqBT71YJWQ9awVu2W+F50WaHZ5xntmtMbLNwa3PCeY15vno8e4eCsYLbgwSDd4Pvg9OHZoqyVimMqI/mkE6XHoaK
T8Rc6GIRcll1O4Hlgr2G/ozAlsWZE5nVTstPGonjVt5YSljKXvtf62AqYJRgYmHQYhJi0GU5m0FmZmiwbXdwcHVMdoZ9dYKlh/mVi5aOjJ1R8VK+WRZUs1uz
XRZhaGmCba94jYTLiFeKcpOnmrhtbJmohtlXo2f/hs6SDlKDVodUBF7TYuFkuWg8aDhru3NyeLp6a4maidKNa48DkO2Vo5aUl2lbZlyzaX2YTZhOY5t7IGor
an9otpwNb19SclWdYHBi7G07bgdu0YRbiRCPRE4UnDlT9mkbajqXhGgqUVx6w4SykdyTjFZbnShoIoMFhDF8pVIIgsV05k5+T4NRoFvSUgpS2FLnXftVmlgq
WeZbjFuYW9tecl55YKNhH2FjYb5j22ViZ9FoU2j6az5rU2xXbyJvl29FdLB1GHbjdwt6/3uhfCF96X82f/CAnYJmg56Js4rMjKuQhJRRlZOVkZWilmWX05ko
ghhOOFQrXLhdzHOpdkx3PFypf+uNC5bBmBGYVJhYTwFPDlNxVZxWaFf6WUdbCVvEXJBeDF5+X8xj7mc6Zddl4mcfaMtoxGpfXjBrxWwXbH11f3lIW2N6AH0A
X72Jj4oYjLSNd47Mjx2Y4poOmzxOgFB9UQBZk1ucYi9igGTsazpyoHWReUd/qYf7iryLcGOsg8qXoFQJVANVq2hUaliKcHgnZ3WezVN0W6KBGoZQkAZOGE5F
TsdPEVPKVDhbrl8TYCVlUWc9bEJscmzjcHh0A3p2eq57CH0afP59ZmXncltTu1xFXehi0mLgYxluIIZaijGN3ZL4bwF5pptaTqhOq06sT5tPoFDRUUd69lFx
UfZTVFMhU39T61WsWINc4V83X0pgL2BQYG1jH2VZaktswXLCcu1374D4gQWCCIVOkPeT4Zf/mVeaWk7wUd1cLWaBaW1cQGbyaXVziWhQfIFQxVLkV0dd/pMm
ZaRrI2s9dDR5gXm9e0t9yoK5g8yIf4lfizmP0ZHRVB+SgE5dUDZT5VM6ctdzlnfpguaOr5nGmciZ0lF3YRqGXlWwenpQdlvTkEeWhU4yatuR51xRXEhjmHqf
bJOXdI9heqpxipaIfIJoF35waFGTbFLyVBuFq4oTf6SOzZDhU2aIiHlBT8JQvlIRUURVU1ctc+pXi1lRX2JfhGB1YXZhZ2GpY7JkOmVsZm9oQm4TdWZ6PXz7
fUx9mX5Lf2uDDoNKhs2KCIpji2aO/ZganY+CuI/Om+hSh2IfZINvwJaZaEFQkWsgbHpvVHp0fVCIQIojZwhO9lA5UCZQZVF8UjhSY1WnVw9YBVrMXvphsmH4
YvNjcmkcailyfXKscy54FHhvfXl3DICpiYuLGYzijtKQY5N1lnqYVZoTnnhRQ1OfU7Nee18mbhtukHOEc/59Q4I3igCK+pZQTk5QC1PkVHxW+lnRW2Rd8V6r
XydiOGVFZ69uVnLQfMqItIChgOGD8IZOioeN6JI3lseYZ58TTpROkk8NU0hUSVQ+Wi9fjF+hYJ9op2qOdFp4gYqeiqSLd5GQTl6byU6kT3xPr1AZUBZRSVFs
Up9SuVL+U5pT41QRVA5ViVdRV6JZfVtUW11bj13lXedd9154XoNeml63XxhgUmFMYpdi2GOnZTtmAmZDZvRnbWghaJdpy2xfbSptaW4vbp11MnaHeGx6P3zg
fQV9GH1efbGAFYADgK+AsYFUgY+CKoNSiEyIYYsbjKKM/JDKkXWScXg/kvyVpJZNmAWZmZrYnTtSW1KrU/dUCFjVYvdv4Ixqj1+euVFLUjtUSlb9ekCRd51g
ntJzRG8JgXB1EV/9YNqaqHLbj7xrZJgDTspW8FdkWL5aWmBoYcdmD2YGaDlosW33ddV9OoJum0JOm09QU8lVBl1vXeZd7mf7bJl0c3gCilCTlojfV1Bep2Mr
ULVQrFGNZwBUyVheWbtbsF9pYk1joWg9a3NuCHB9kcdygHgVeCZ5bWWOfTCD3IjBjwmWm1JkVyhnUH9qjKFRtFdClipYOmmKgLRUsl0OV/x4lZ36T1xSSlSL
ZD5mKGcUZ/V6hHtWfSKTL2hcm617OVMZUYpSN1vfYvZkrmTmZy1ruoWpltF2kJvWY0yTBpurdr9mUk4JUJhTwlxxYOhkkmVjaF9x5nPKdSN7l36ChpWLg4zb
kXiZEGWsZqtri07VTtRPOk9/UjpT+FPyVeNW21jrWctZyVn/W1BcTV4CXitf12AdYwdlL1tcZa9lvWXoZ51rYmt7bA9zRXlJecF8+H0ZfSuAooECgfOJlope
immKZoqMiu6Mx4zclsyY/GtvTotPPE+NUVBbV1v6YUhjAWZCayFuy2y7cj50vXXUeMF5OoAMgDOB6oSUj55sUJ5/Xw+LWJ0revqO+FuNlutOA1PxV/dZMVrJ
W6RgiW5/bwZ1vozqW5+FAHvgUHJn9IKdXGGFSn4egg5RmVwEY2iNZmWccW55Pn0XgAWLHY7KkG6Gx5CqUB9S+lw6Z1NwfHI1kUyRyJMrguVbwl8xYPlOO1PW
W4hiS2cxa4py6XPgei6Ba42jkVKZllESU9dUalv/Y4hqOX2slwBW2lPOVGhbl1wxXd5P7mEBYv5tMnnAect9Qn5Nf9KB7YIfhJCIRolyi5COdI8vkDGRS5Fs
lsaRnE7AT09RRVNBX5NiDmfUbEFuC3NjfiaRzZKDU9RZGVu/bdF5XX4ufJtYfnGfUfqIU4/wT8pc+2Yld6x644Icmf9Rxl+qZexpb2uJbfNulm9kdv59FF3h
kHWRh5gGUeZSHWJAZpFm2W4aXrZ90n9yZviFr4X3ivhSqVPZWXNej1+QYFWS5JZkULdRH1LdUyBTR1PsVOhVRlUxVhdZaFm+WjxbtVwGXA9cEVwaXoReil7g
X3Bif2KEYttjjGN3ZgdmDGYtZnZnfmiiah9qNWy8bYhuCW5YcTxxJnFndcd3AXhdeQF5ZXnweuB7EXynfTmAloPWhIuFSYhdiPOKH4o8ilSKc4xhjN6RpJJm
k36UGJacl5hOCk4ITh5OV1GXUnBXzlg0WMxbIl44YMVk/mdhZ1ZtRHK2dXN6Y4S4i3KRuJMgVjFX9Jj+Yu1pDWuWce1+VIB3gnKJ5pjfh1WPsVw7TzhP4U+1
VQdaIFvdW+lfw2FOYy9lsGZLaO5pm214bfF1M3W5dx95XnnmfTOB44KvhaqJqoo6jquPm5Aykd2XB066TsFSA1h1WOxcC3UaXD2BTooKj8WWY5dteyWKz5gI
kWJW81OokBdUOVeCXiVjqGw0cIp3YXyLf+CIcJBCkVSTEJMYlo90XprEXQddaWVwZ6KNqJbbY25nSWkZg8WYF5bAiP5vhGR6W/hOFnAsdV1mL1HEUjZS4lnT
X4FgJ2IQZT9ldGYfZnRo8mgWa2NuBXJydR9223y+gFZY8Ij9iX+KoIqTisuQHZGSl1KXWWWJeg6BBpa7Xi1g3GIaZaVmFGeQd/N6TXxNfj6BCoysjWSN4Y5f
eKlSB2LZY6VkQmKYii16g3vAiqyW6n12ggyHSU7ZUUhTQ1NgW6NcAlwWXd1iJmJHZLBoE2g0bMltRW0XZ9NvXHFOcX1ly3p/e6192n5Kf6iBeoIbgjmFpopu
jM6N9ZB4kHeSrZKRlYObrlJNVYRvOHE2UWh5hX5VgbN8zlZMWFFcqGOqZv5m/Wlactl1j3WOeQ55VnnffJd9IH1EhgeKNJY7kGGfIFDnUnVTzFPiUAlVqlju
WU9yPVuLXGRTHWDjYPNjXGODYz9ju2TNZelm+V3jac1p/W8VceVOiXXpdvh6k3zffc99nIBhg0mDWIRshLyF+4jFjXCQAZBtk5eXHJoSUM9Yl2GOgdOFNY0I
kCBPw1B0UkdTc2BvY0lnX24sjbOQH0/XXF6MymXPfZpTUoiWUXZjw1tYW2tcCmQNZ1GQXE7WWRpZKmxwilFVPlgVWaVg8GJTZ8GCNWlVlkCZxJooT1NYBlv+
gBBcsV4vX4VgIGFLYjRm/2zwbt6AzoF/gtSIi4y4kACQLpaKntub207jU/BZJ3sskY2YTJ35bt1wJ1NTVURbhWJYYp5i02yib+90IooXlDhvwYr+gzhR54b4
U+pT6U9GkFSPsFlqgTFd/Xrqj79o2ow3cvicSGo9irBOOVNYVgZXZmLFY6Jl5mtObeFuW3Ctd+1673uqfbuAPYDGhsuKlZNbVuNYx18+Za1mlmqAa7V1N4rH
UCR35VcwXxtgZWZ6bGB19Hoaf26B9IcYkEWZs3vJdVx6+XtRhMSQEHnpepKDNlrhd0BOLU7yW5lf4GK9Zjxn8WzohmuId4o7kU6S85nQahdwJnMqgueEV4yv
TgFRRlHLVYtb9V4WXjNegV8UXzVfa1+0YfJjEWaiZx1vbnJSdTp3OoB0gTmBeId2ir+K3I2FjfOSmpV3mAKc5VLFY1d29GcVbIhzzYzDk66Wc20lWJxpDmnM
j/2TmnXbkBpYWmgCY7Rp+09Dbyxn2I+7hSZ9tJNUaT9vcFdqWPdbLH0scipUCpHjnbROrU9OUFxQdVJDjJ5USFgkW5peHV6VXq1e918fYIxitWM6Y9Bor2xA
eId5jnoLfeCCR4oCiuaORJATkLiRLZHYnw5s5WRYZOJldW70doR7G5Bpk9FuulTyX7lkpI9Nj+2SRFF4WGtZKVxVXpdt+36PdRyMvI7imFtwuU8da79vsXUw
lvtRTlQQWDVYV1msXGBfkmWXZ1xuIXZ7g9+M7ZAUkP2TTXgleDpSql6mVx9ZdGASUBJRWlGsUc1SAFUQWFRYWFlXW5Vc9l2LYLxilWQtZ3FoQ2i8aN92123Y
bm9tm3BvcchfU3XYeXd7SXtUe1J81n1xUjCEY4VpheSKDosEjEaOD5ADkA+UGZZ2mC2aMJXYUM1S1VQMWAJcDmGnZJ5tHnezeuWA9IQEkFOShVzgnQdTP1+X
X7NtnHJ5d2N5v3vka9Jy7IqtaANqYVH4eoFpNFxKnPaC61vFkUlwHlZ4XG9gx2VmbIyMWpBBmBNUUWbHkg1ZSJCjUYVOTVHqhZmLDnBYY3qTS2limbR+BHV3
U1dpYI7fluNsXU6MXDxfEI/pUwKM0YCJhnle/2XlTnNRZVmCXD+X7k77WYpfzYqNb+F5sHliW+eEcXMrcbFedF/1Y3tkmnHDfJhOQ178TktX3FaiYKlvw30N
gP2BM4G/j7KJl4akXfRiimStiYdnd2zibT50Nng0WkZ/dYKtmaxP817DYt1jkmVXZ292w3JMgMyAuo8pkU1QDVf5WpJohWlzcWRy/Yy3WPKM4JZqkBmHf3nk
d+eEKU8vUmVTWmLNZ89synZ9e5R8lYI2hYSP62bdbyByBn4bg6uZwZ6mUf17sXhye7iAh3tIauheYYCMdVF1YFFrkmJujHZ6kZea6k8Qf3BinHtPlaWc6VZ6
WFmG5Ja8TzRSJFNKU81T214GZCxlkWd/bD5sTnJIcq9z7XVUfkGCLIXpjKl7xJHGcWmYEpjvYz1maXVqduR40IVDhu5TKlNRVCZZg16HX3xgsmJJYnliq2WQ
a9RszHWydq54kXnYfct/d4CliKuKuYy7kH+XXpjbagt8OFCZXD5frmeHa9h0NXcJf46fO2fKehdTOXWLmu1fZoGdg/GAmF88X8V1YntGkDxoZ1nrWpt9EHZ+
iyxP9V9qahlsN28CdOJ5aIhoilWMeV7fY891xXnSgteTKJLyhJyG7ZwtVMFfbGWMbVxwFYynjNOYO2VPdPZODU7YV+BZK1pmW8xRqF4DXpxgFmJ2ZXdlp2Zu
bW5yNnsmgVCBmoKZi1yMoIzmjXSWHJZET65kq2tmgh6EYYVqkOhcAWlTmKiEeoVXTw9Sb1+pXkVnDXmPgXmJB4mGbfVfF2JVbLhOz3Jpm5JSBlQ7VnRYs2Gk
Ym5xGllufIl83n0blvBlh4BeThlPdVF1WEBeY15zXwpnxE4mhT2ViZZbfHOYAVD7WMF2VninUiV3pYURe4ZQT1kJckd7x33oj7qP1JBNT79SyVopXwGXrU/d
gheS6lcDY1VraXUriNyPFHpCUt9Yk2FVYgpmrmvNfD+D6VAjT/hTBVRGWDFZSVudXPBc710pXpZisWNnZT5luWcLbNVs4XD5eDJ+K4DegrOEDITshwKJEooq
jEqQppLSmP2c851sTk9OoVCNUlZXSlmoXj1f2F/ZYj9mtGcbZ9Bo0lGSfSGAqoGoiwCMjIy/kn6WMlQgmCxTF1DVU1xYqGSyZzRyZ3dmekaR5lLDbKFrhlgA
XkxZVGcsf/tR4XbGZGl46JtUnrtXy1m5ZidnmmvOVOlp2V5VgZxnlZuqZ/6cUmhdTqZP41PIYrlnK2yrj8RPrX5tnr9OB2FiboBvK4UTVHNnKptFXfN7lVys
W8aHHG5KhNF6FIEIWZl8jWwRdyBS2VkicSFyX3fblyedYWkLWn9aGFGlVA1UfWYOdt+P95KYnPRZ6nJdbsVRTWjJfb997JdinrpkeGohgwJZhFtfa9tzG3by
fbKAF4SZUTJnKJ7Zdu5nYlL/mQVcJGI7fH6MsFVPYLZ9C5WAUwFOX1G2WRxyOoA2kc5fJXfiU4RfeX0EhayKM46Nl1Zn84WulFNhCWEIbLl2UortjzhVL09R
USpSx1PLW6VefWCgYYJj1mcJZ9puZ22MczZzN3UxeVCI1YqYkEqQkZD1lsSHjVkVTohPWU4OiomPP5gQUK1efFmWW7leuGPaY/pkwWbcaUpp2G0LbrZxlHUo
eq9/ioAAhEmEyYmBiyGOCpBlln2ZCmF+YpFrMmyDbXR/zH/8bcB/hYe6iPhnZYOxmDyW920bfWGEPZFqTnFTdV1QawRv64XNhi2Jp1IpVA9cZWdOaKh0BnSD
deKIz4jhkcyW4pZ4X4tzh3rLhE5joHVlUoltQW6cdAl1WXhrfJKWhnrcn41PtmFuZcWGXE6GTq5Q2k4hUcxb7mWZaIFtvHMfdkJ3rXocfOeCb4rSkHyRz5Z1
mBhSm33RUCtTmGeXbctx0HQzgeiPKpajnFeen3RgWEFtmX0vmF5O5E82T4tRt1KxXbpgHHOyeTyC05I0lreW9pcKnpefYmama3RSF1KjcMiIwl7JYEthkG8j
cUl8Pn30gG+E7pAjkyxUQptvatNwiYzCje+XMlK0WkFeyl8EZxdpfGmUbWpvD3Jicvx77YABgH6HS5DOUW2ek3mEgIuTMorWUC1UjIpxa2qMxIEHYNFnoJ3y
TplOmJwQimuFwYVoaQBufniXgVUAAAArXwxOEE4VTipOMU42TjxOP05CTlZOWE6CToWMa06KghJfDU6OTp5On06gTqJOsE6zTrZOzk7NTsROxk7CTtdO3k7t
Tt9O908JT1pPME9bT11PV09HT3ZPiE+PT5hPe09pT3BPkU9vT4ZPllEYT9RP30/OT9hP20/RT9pP0E/kT+VQGlAoUBRQKlAlUAVPHE/2UCFQKVAsT/5P71AR
UAZQQ1BHZwNQVVBQUEhQWlBWUGxQeFCAUJpQhVC0ULJQyVDKULNQwlDWUN5Q5VDtUONQ7lD5UPVRCVEBUQJRFlEVURRRGlEhUTpRN1E8UTtRP1FAUVJRTFFU
UWJ6+FFpUWpRblGAUYJW2FGMUYlRj1GRUZNRlVGWUaRRplGiUalRqlGrUbNRsVGyUbBRtVG9UcVRyVHbUeCGVVHpUe1R8FH1Uf5SBFILUhRSDlInUipSLlIz
UjlST1JEUktSTFJeUlRSalJ0UmlSc1J/Un1SjVKUUpJScVKIUpGPqI+nUqxSrVK8UrVSwVLNUtdS3lLjUuaY7VLgUvNS9VL4UvlTBlMIdThTDVMQUw9TFVMa
UyNTL1MxUzNTOFNAU0ZTRU4XU0lTTVHWU15TaVNuWRhTe1N3U4JTllOgU6ZTpVOuU7BTtlPDfBKW2VPfZvxx7lPuU+hT7VP6VAFUPVRAVCxULVQ8VC5UNlQp
VB1UTlSPVHVUjlRfVHFUd1RwVJJUe1SAVHZUhFSQVIZUx1SiVLhUpVSsVMRUyFSoVKtUwlSkVL5UvFTYVOVU5lUPVRRU/VTuVO1U+lTiVTlVQFVjVUxVLlVc
VUVVVlVXVThVM1VdVZlVgFSvVYpVn1V7VX5VmFWeVa5VfFWDValVh1WoVdpVxVXfVcRV3FXkVdRWFFX3VhZV/lX9VhtV+VZOVlBx31Y0VjZWMlY4VmtWZFYv
VmxWalaGVoBWilagVpRWj1alVq5Wtla0VsJWvFbBVsNWwFbIVs5W0VbTVtdW7lb5VwBW/1cEVwlXCFcLVw1XE1cYVxZVx1ccVyZXN1c4V05XO1dAV09XaVfA
V4hXYVd/V4lXk1egV7NXpFeqV7BXw1fGV9RX0lfTWApX1lfjWAtYGVgdWHJYIVhiWEtYcGvAWFJYPVh5WIVYuVifWKtYuljeWLtYuFiuWMVY01jRWNdY2VjY
WOVY3FjkWN9Y71j6WPlY+1j8WP1ZAlkKWRBZG2imWSVZLFktWTJZOFk+etJZVVlQWU5ZWllYWWJZYFlnWWxZaVl4WYFZnU9eT6tZo1myWcZZ6FncWY1Z2Vna
WiVaH1oRWhxaCVoaWkBabFpJWjVaNlpiWmpamlq8Wr5ay1rCWr1a41rXWuZa6VrWWvpa+1sMWwtbFlsyWtBbKls2Wz5bQ1tFW0BbUVtVW1pbW1tlW2lbcFtz
W3VbeGWIW3pbgFuDW6ZbuFvDW8dbyVvUW9Bb5FvmW+Jb3lvlW+tb8Fv2W/NcBVwHXAhcDVwTXCBcIlwoXDhcOVxBXEZcTlxTXFBcT1txXGxcbk5iXHZceVyM
XJFclFmbXKtcu1y2XLxct1zFXL5cx1zZXOlc/Vz6XO1djFzqXQtdFV0XXVxdH10bXRFdFF0iXRpdGV0YXUxdUl1OXUtdbF1zXXZdh12EXYJdol2dXaxdrl29
XZBdt128XcldzV3TXdJd1l3bXetd8l31XgteGl4ZXhFeG142XjdeRF5DXkBeTl5XXlReX15iXmReR151XnZeep68Xn9eoF7BXsJeyF7QXs9e1l7jXt1e2l7b
XuJe4V7oXule7F7xXvNe8F70Xvhe/l8DXwlfXV9cXwtfEV8WXylfLV84X0FfSF9MX05fL19RX1ZfV19ZX2FfbV9zX3dfg1+CX39fil+IX5Ffh1+eX5lfmF+g
X6hfrV+8X9Zf+1/kX/hf8V/dYLNf/2AhYGBgGWAQYClgDmAxYBtgFWArYCZgD2A6YFpgQWBqYHdgX2BKYEZgTWBjYENgZGBCYGxga2BZYIFgjWDnYINgmmCE
YJtglmCXYJJgp2CLYOFguGDgYNNgtF/wYL1gxmC1YNhhTWEVYQZg9mD3YQBg9GD6YQNhIWD7YPFhDWEOYUdhPmEoYSdhSmE/YTxhLGE0YT1hQmFEYXNhd2FY
YVlhWmFrYXRhb2FlYXFhX2FdYVNhdWGZYZZhh2GsYZRhmmGKYZFhq2GuYcxhymHJYfdhyGHDYcZhumHLf3lhzWHmYeNh9mH6YfRh/2H9Yfxh/mIAYghiCWIN
YgxiFGIbYh5iIWIqYi5iMGIyYjNiQWJOYl5iY2JbYmBiaGJ8YoJiiWJ+YpJik2KWYtRig2KUYtdi0WK7Ys9i/2LGZNRiyGLcYsxiymLCYsdim2LJYwxi7mLx
YydjAmMIYu9i9WNQYz5jTWQcY09jlmOOY4Bjq2N2Y6Njj2OJY59jtWNrY2ljvmPpY8BjxmPjY8lj0mP2Y8RkFmQ0ZAZkE2QmZDZlHWQXZChkD2RnZG9kdmRO
ZSpklWSTZKVkqWSIZLxk2mTSZMVkx2S7ZNhkwmTxZOeCCWTgZOFirGTjZO9lLGT2ZPRk8mT6ZQBk/WUYZRxlBWUkZSNlK2U0ZTVlN2U2ZTh1S2VIZVZlVWVN
ZVhlXmVdZXJleGWCZYOLimWbZZ9lq2W3ZcNlxmXBZcRlzGXSZdtl2WXgZeFl8WdyZgpmA2X7Z3NmNWY2ZjRmHGZPZkRmSWZBZl5mXWZkZmdmaGZfZmJmcGaD
ZohmjmaJZoRmmGadZsFmuWbJZr5mvGbEZrhm1mbaZuBmP2bmZulm8Gb1ZvdnD2cWZx5nJmcnlzhnLmc/ZzZnQWc4ZzdnRmdeZ2BnWWdjZ2RniWdwZ6lnfGdq
Z4xni2emZ6FnhWe3Z+9ntGfsZ7Nn6We4Z+Rn3mfdZ+Jn7me5Z85nxmfnapxoHmhGaCloQGhNaDJoTmizaCtoWWhjaHdof2ifaI9orWiUaJ1om2iDaq5ouWh0
aLVooGi6aQ9ojWh+aQFoymkIaNhpImkmaOFpDGjNaNRo52jVaTZpEmkEaNdo42klaPlo4GjvaShpKmkaaSNpIWjGaXlpd2lcaXhpa2lUaX5pbmk5aXRpPWlZ
aTBpYWleaV1pgWlqabJprmnQab9pwWnTab5pzlvoacpp3Wm7acNpp2ouaZFpoGmcaZVptGneaehqAmobaf9rCmn5afJp52oFabFqHmntahRp62oKahJqwWoj
ahNqRGoManJqNmp4akdqYmpZamZqSGo4aiJqkGqNaqBqhGqiaqNql4YXartqw2rCarhqs2qsat5q0Wrfaqpq2mrqavtrBYYWavprEmsWmzFrH2s4azd23Gs5
mO5rR2tDa0lrUGtZa1RrW2tfa2FreGt5a39rgGuEa4NrjWuYa5Vrnmuka6prq2uva7JrsWuza7drvGvGa8tr02vfa+xr62vza++evmwIbBNsFGwbbCRsI2xe
bFVsYmxqbIJsjWyabIFsm2x+bGhsc2ySbJBsxGzxbNNsvWzXbMVs3WyubLFsvmy6bNts72zZbOptH4hNbTZtK209bThtGW01bTNtEm0MbWNtk21kbVpteW1Z
bY5tlW/kbYVt+W4VbgpttW3HbeZtuG3Gbext3m3Mbeht0m3Fbfpt2W3kbdVt6m3ubi1ubm4ubhlucm5fbj5uI25rbitudm5Nbh9uQ246bk5uJG7/bh1uOG6C
bqpumG7Jbrdu0269bq9uxG6ybtRu1W6PbqVuwm6fb0FvEXBMbuxu+G7+bz9u8m8xbu9vMm7Mbz5vE273b4Zvem94b4FvgG9vb1tv829tb4JvfG9Yb45vkW/C
b2Zvs2+jb6FvpG+5b8Zvqm/fb9Vv7G/Ub9hv8W/ub9twCXALb/pwEXABcA9v/nAbcBpvdHAdcBhwH3AwcD5wMnBRcGNwmXCScK9w8XCscLhws3CucN9wy3Dd
cNlxCXD9cRxxGXFlcVVxiHFmcWJxTHFWcWxxj3H7cYRxlXGocaxx13G5cb5x0nHJcdRxznHgcexx53H1cfxx+XH/cg1yEHIbcihyLXIscjByMnI7cjxyP3JA
ckZyS3JYcnRyfnKCcoFyh3KScpZyonKncrlysnLDcsZyxHLOctJy4nLgcuFy+XL3UA9zF3MKcxxzFnMdczRzL3MpcyVzPnNOc0+e2HNXc2pzaHNwc3hzdXN7
c3pzyHOzc85zu3PAc+Vz7nPedKJ0BXRvdCVz+HQydDp0VXQ/dF90WXRBdFx0aXRwdGN0anR2dH50i3SedKd0ynTPdNRz8XTgdON053TpdO508nTwdPF0+HT3
dQR1A3UFdQx1DnUNdRV1E3UedSZ1LHU8dUR1TXVKdUl1W3VGdVp1aXVkdWd1a3VtdXh1dnWGdYd1dHWKdYl1gnWUdZp1nXWldaN1wnWzdcN1tXW9dbh1vHWx
dc11ynXSddl143Xedf51/3X8dgF18HX6dfJ183YLdg12CXYfdid2IHYhdiJ2JHY0djB2O3ZHdkh2RnZcdlh2YXZidmh2aXZqdmd2bHZwdnJ2dnZ4dnx2gHaD
doh2i3aOdpZ2k3aZdpp2sHa0drh2uXa6dsJ2zXbWdtJ23nbhduV253bqhi92+3cIdwd3BHcpdyR3HncldyZ3G3c3dzh3R3dad2h3a3dbd2V3f3d+d3l3jneL
d5F3oHeed7B3tne5d793vHe9d7t3x3fNd9d32nfcd+N37nf8eAx4EnkmeCB5KnhFeI54dHiGeHx4mniMeKN4tXiqeK940XjGeMt41Hi+eLx4xXjKeOx453ja
eP149HkHeRJ5EXkZeSx5K3lAeWB5V3lfeVp5VXlTeXp5f3mKeZ15p59Leap5rnmzebl5unnJedV553nseeF543oIeg16GHoZeiB6H3mAejF6O3o+ejd6Q3pX
ekl6YXpiemmfnXpwenl6fXqIepd6lXqYepZ6qXrIerB6tnrFesR6v5CDesd6ynrNes961XrTetl62nrdeuF64nrmeu168HsCew97CnsGezN7GHsZex57NXso
ezZ7UHt6ewR7TXsLe0x7RXt1e2V7dHtne3B7cXtse257nXuYe597jXuce5p7i3uSe497XXuZe8t7wXvMe897tHvGe9176XwRfBR75nvlfGB8AHwHfBN783v3
fBd8DXv2fCN8J3wqfB98N3wrfD18THxDfFR8T3xAfFB8WHxffGR8VnxlfGx8dXyDfJB8pHytfKJ8q3yhfKh8s3yyfLF8rny5fL18wHzFfMJ82HzSfNx84ps7
fO988nz0fPZ8+n0GfQJ9HH0VfQp9RX1LfS59Mn0/fTV9Rn1zfVZ9Tn1yfWh9bn1PfWN9k32JfVt9j319fZt9un2ufaN9tX3Hfb19q349faJ9r33cfbh9n32w
fdh93X3kfd59+33yfeF+BX4KfiN+IX4SfjF+H34Jfgt+In5GfmZ+O341fjl+Q343fjJ+On5nfl1+Vn5efll+Wn55fmp+aX58fnt+g33Vfn2Prn5/foh+iX6M
fpJ+kH6TfpR+ln6Ofpt+nH84fzp/RX9Mf01/Tn9Qf1F/VX9Uf1h/X39gf2h/aX9nf3h/gn+Gf4N/iH+Hf4x/lH+ef51/mn+jf69/sn+5f65/tn+4i3F/xX/G
f8p/1X/Uf+F/5n/pf/N/+ZjcgAaABIALgBKAGIAZgByAIYAogD+AO4BKgEaAUoBYgFqAX4BigGiAc4BygHCAdoB5gH2Af4CEgIaAhYCbgJOAmoCtUZCArIDb
gOWA2YDdgMSA2oDWgQmA74DxgRuBKYEjgS+BS5aLgUaBPoFTgVGA/IFxgW6BZYFmgXSBg4GIgYqBgIGCgaCBlYGkgaOBX4GTgamBsIG1gb6BuIG9gcCBwoG6
gcmBzYHRgdmB2IHIgdqB34HggeeB+oH7gf6CAYICggWCB4IKgg2CEIIWgimCK4I4gjOCQIJZgliCXYJagl+CZIJigmiCaoJrgi6CcYJ3gniCfoKNgpKCq4Kf
gruCrILhguOC34LSgvSC84L6g5ODA4L7gvmC3oMGgtyDCYLZgzWDNIMWgzKDMYNAgzmDUINFgy+DK4MXgxiDhYOag6qDn4Oig5aDI4OOg4eDioN8g7WDc4N1
g6CDiYOog/SEE4Prg86D/YQDg9iEC4PBg/eEB4Pgg/KEDYQihCCDvYQ4hQaD+4RthCqEPIVahISEd4RrhK2EboSChGmERoQshG+EeYQ1hMqEYoS5hL+En4TZ
hM2Eu4TahNCEwYTGhNaEoYUhhP+E9IUXhRiFLIUfhRWFFIT8hUCFY4VYhUiFQYYChUuFVYWAhaSFiIWRhYqFqIVthZSFm4XqhYeFnIV3hX6FkIXJhbqFz4W5
hdCF1YXdheWF3IX5hgqGE4YLhf6F+oYGhiKGGoYwhj+GTU5VhlSGX4ZnhnGGk4ajhqmGqoaLhoyGtoavhsSGxoawhsmII4arhtSG3obphuyG34bbhu+HEocG
hwiHAIcDhvuHEYcJhw2G+YcKhzSHP4c3hzuHJYcphxqHYIdfh3iHTIdOh3SHV4doh26HWYdTh2OHaogFh6KHn4eCh6+Hy4e9h8CH0JbWh6uHxIezh8eHxoe7
h++H8ofgiA+IDYf+h/aH94gOh9KIEYgWiBWIIoghiDGINog5iCeIO4hEiEKIUohZiF6IYohriIGIfoieiHWIfYi1iHKIgoiXiJKIroiZiKKIjYikiLCIv4ix
iMOIxIjUiNiI2YjdiPmJAoj8iPSI6IjyiQSJDIkKiROJQ4keiSWJKokriUGJRIk7iTaJOIlMiR2JYIleiWaJZIltiWqJb4l0iXeJfomDiYiJiomTiZiJoYmp
iaaJrImvibKJuom9ib+JwInaidyJ3YnnifSJ+IoDihaKEIoMihuKHYolijaKQYpbilKKRopIinyKbYpsimKKhYqCioSKqIqhipGKpYqmipqKo4rEis2Kwora
iuuK84rniuSK8YsUiuCK4or3it6K24sMiweLGorhixaLEIsXiyCLM5eriyaLK4s+iyiLQYtMi0+LTotJi1aLW4tai2uLX4tsi2+LdIt9i4CLjIuOi5KLk4uW
i5mLmow6jEGMP4xIjEyMToxQjFWMYoxsjHiMeoyCjImMhYyKjI2MjoyUjHyMmGIdjK2Mqoy9jLKMs4yujLaMyIzBjOSM44zajP2M+oz7jQSNBY0KjQeND40N
jRCfTo0TjM2NFI0WjWeNbY1xjXONgY2ZjcKNvo26jc+N2o3WjcyN243LjeqN643fjeON/I4IjgmN/44djh6OEI4fjkKONY4wjjSOSo5HjkmOTI5QjkiOWY5k
jmCOKo5jjlWOdo5yjnyOgY6HjoWOhI6LjoqOk46RjpSOmY6qjqGOrI6wjsaOsY6+jsWOyI7LjtuO4478jvuO647+jwqPBY8VjxKPGY8TjxyPH48bjwyPJo8z
jzuPOY9Fj0KPPo9Mj0mPRo9Oj1ePXI9ij2OPZI+cj5+Po4+tj6+Pt4/aj+WP4o/qj++Qh4/0kAWP+Y/6kBGQFZAhkA2QHpAWkAuQJ5A2kDWQOY/4kE+QUJBR
kFKQDpBJkD6QVpBYkF6QaJBvkHaWqJBykIKQfZCBkICQipCJkI+QqJCvkLGQtZDikORiSJDbkQKREpEZkTKRMJFKkVaRWJFjkWWRaZFzkXKRi5GJkYKRopGr
ka+RqpG1kbSRupHAkcGRyZHLkdCR1pHfkeGR25H8kfWR9pIekf+SFJIskhWSEZJekleSRZJJkmSSSJKVkj+SS5JQkpySlpKTkpuSWpLPkrmSt5Lpkw+S+pNE
ky6TGZMikxqTI5M6kzWTO5Nck2CTfJNuk1aTsJOsk62TlJO5k9aT15Pok+WT2JPDk92T0JPIk+SUGpQUlBOUA5QHlBCUNpQrlDWUIZQ6lEGUUpRElFuUYJRi
lF6UapIplHCUdZR3lH2UWpR8lH6UgZR/lYKVh5WKlZSVlpWYlZmVoJWolaeVrZW8lbuVuZW+lcpv9pXDlc2VzJXVldSV1pXcleGV5ZXiliGWKJYuli+WQpZM
lk+WS5Z3llyWXpZdll+WZpZylmyWjZaYlpWWl5aqlqeWsZaylrCWtJa2lriWuZbOlsuWyZbNiU2W3JcNltWW+ZcElwaXCJcTlw6XEZcPlxaXGZcklyqXMJc5
lz2XPpdEl0aXSJdCl0mXXJdgl2SXZpdoUtKXa5dxl3mXhZd8l4GXepeGl4uXj5eQl5yXqJeml6OXs5e0l8OXxpfIl8uX3Jftn0+X8nrfl/aX9ZgPmAyYOJgk
mCGYN5g9mEaYT5hLmGuYb5hwmHGYdJhzmKqYr5ixmLaYxJjDmMaY6ZjrmQOZCZkSmRSZGJkhmR2ZHpkkmSCZLJkumT2ZPplCmUmZRZlQmUuZUZlSmUyZVZmX
mZiZpZmtma6ZvJnfmduZ3ZnYmdGZ7ZnumfGZ8pn7mfiaAZoPmgWZ4poZmiuaN5pFmkKaQJpDmj6aVZpNmluaV5pfmmKaZZpkmmmaa5pqmq2asJq8msCaz5rR
mtOa1Jremt+a4prjmuaa75rrmu6a9Jrxmvea+5sGmxibGpsfmyKbI5slmyebKJspmyqbLpsvmzKbRJtDm0+bTZtOm1GbWJt0m5Obg5uRm5abl5ufm6CbqJu0
m8Cbypu5m8abz5vRm9Kb45vim+Sb1JvhnDqb8pvxm/CcFZwUnAmcE5wMnAacCJwSnAqcBJwunBucJZwknCGcMJxHnDKcRpw+nFqcYJxnnHaceJznnOyc8J0J
nQic650DnQadKp0mna+dI50fnUSdFZ0SnUGdP50+nUadSJ1dnV6dZJ1RnVCdWZ1ynYmdh52rnW+dep2anaSdqZ2yncSdwZ27nbidup3Gnc+dwp3ZndOd+J3m
ne2d7539nhqeG54ennWeeZ59noGeiJ6Lnoyekp6VnpGenZ6lnqmeuJ6qnq2XYZ7Mns6ez57QntSe3J7ent2e4J7lnuie7570nvae9575nvue/J79nwefCHa3
nxWfIZ8snz6fSp9Sn1SfY59fn2CfYZ9mn2efbJ9qn3efcp92n5WfnJ+gWC9px5BZdGRR3HGZAAAB0H6KiRyTSJKIhNxPyXC7ZjFoyJL5ZvtfRU4oTuFO/E8A
TwNPOU9WT5JPik+aT5RPzVBAUCJP/1AeUEZQcFBCUJRQ9FDYUUpRZFGdUb5R7FIVUpxSplLAUttTAFMHUyRTclOTU7JT3foOVJxUilSpVP9VhldZV2VXrFfI
V8f6D/oQWJ5YslkLWVNZW1ldWWNZpFm6W1ZbwHUvW9hb7FweXKZculz1XSddU/oRXUJdbV24Xbld0F8hXzRfZ1+3X95gXWCFYIpg3mDVYSBg8mERYTdhMGGY
YhNipmP1ZGBknWTOZU5mAGYVZjtmCWYuZh5mJGZlZldmWfoSZnNmmWagZrJmv2b6Zw75KWdmZ7toUmfAaAFoRGjP+hNpaPoUaZhp4mowamtqRmpzan5q4mrk
a9ZsP2xcbIZsb2zabQRth21vbZZtrG3Pbfht8m38bjluXG4nbjxuv2+Ib7Vv9XAFcAdwKHCFcKtxD3EEcVxxRnFH+hVxwXH+crFyvnMk+hZzd3O9c8lz1nPj
c9J0B3P1dCZ0KnQpdC50YnSJdJ91AXVvdoJ2nHaedpt2pvoXd0ZSr3gheE54ZHh6eTD6GPoZ+hp5lPobeZt60Xrn+hx663ue+h19SH1cfbd9oH3WflJ/R3+h
+h6DAYNig3+Dx4P2hEiEtIVThVmFa/ofhbD6IPohiAeI9YoSijeKeYqnir6K3/oiivaLU4t/jPCM9I0SjXb6I47P+iT6JZBnkN76JpEVkSeR2pHXkd6R7ZHu
keSR5ZIGkhCSCpI6kkCSPJJOklmSUZI5kmeSp5J3kniS55LXktmS0PonktWS4JLTkyWTIZL7+iiTHpL/kx2TApNwk1eTpJPGk96T+JQxlEWUSJWS+dz6KZad
lq+XM5c7l0OXTZdPl1GXVZhXmGX6KvormSf6LJmemk6a2Zrcm3WbcpuPm7Gbu5wAnXCda/otnhme0QAAAAIhcCFxIXIhcyF0IXUhdiF3IXghef/i/+T/B/8C
AAAAvOAA4AHgAuAD4ATgBeAG4AfgCOAJ4ArgC+AM4A3gDuAP4BDgEeAS4BPgFOAV4BbgF+AY4BngGuAb4BzgHeAe4B/gIOAh4CLgI+Ak4CXgJuAn4CjgKeAq
4CvgLOAt4C7gL+Aw4DHgMuAz4DTgNeA24DfgOOA54DrgO+A84D3gPuA/4EDgQeBC4EPgROBF4EbgR+BI4EngSuBL4EzgTeBO4E/gUOBR4FLgU+BU4FXgVuBX
4FjgWeBa4FvgXOBd4F7gX+Bg4GHgYuBj4GTgZeBm4GfgaOBp4Grga+Bs4G3gbuBv4HDgceBy4HPgdOB14Hbgd+B44HngeuB74HzgfeB+4H/ggOCB4ILgg+CE
4IXghuCH4IjgieCK4IvgjOCN4I7gj+CQ4JHgkuCT4JTgleCW4JfgmOCZ4Jrgm+Cc4J3gnuCf4KDgoeCi4KPgpOCl4Kbgp+Co4KngquCr4KzgreCu4K/gsOCx
4LLgs+C04LXgtuC34LjgueC64LvgvOC94L7gv+DA4MHgwuDD4MTgxeDG4MfgyODJ4Mrgy+DM4M3gzuDP4NDg0eDS4NPg1ODV4Nbg1+DY4Nng2uDb4Nzg3eDe
4N/g4ODh4OLg4+Dk4OXg5uDn4Ojg6eDq4Ovg7ODt4O7g7+Dw4PHg8uDz4PTg9eD24Pfg+OD54Prg++D84P3g/uD/4QDhAeEC4QPhBOEF4QbhB+EI4QnhCuEL
4QzhDeEO4Q/hEOER4RLhE+EU4RXhFuEX4RjhGeEa4RvhHOEd4R7hH+Eg4SHhIuEj4SThJeEm4SfhKOEp4SrhK+Es4S3hLuEv4TDhMeEy4TPhNOE14TbhN+E4
4TnhOuE74TzhPeE+4T/hQOFB4ULhQ+FE4UXhRuFH4UjhSeFK4UvhTOFN4U7hT+FQ4VHhUuFT4VThVeFW4VfhWOFZ4VrhW+Fc4V3hXuFf4WDhYeFi4WPhZOFl
4WbhZ+Fo4WnhauFr4WzhbeFu4W/hcOFx4XLhc+F04XXhduF34XjheeF64XvhfOF94X7hf+GA4YHhguGD4YThheGG4YfhiOGJ4Yrhi+GM4Y3hjuGP4ZDhkeGS
4ZPhlOGV4Zbhl+GY4ZnhmuGb4ZzhneGe4Z/hoOGh4aLho+Gk4aXhpuGn4ajhqeGq4avhrOGt4a7hr+Gw4bHhsuGz4bThteG24bfhuOG54brhu+G84b3hvuG/
4cDhweHC4cPhxOHF4cbhx+HI4cnhyuHL4czhzeHO4c/h0OHR4dLh0+HU4dXh1uHX4djh2eHa4dvh3OHd4d7h3+Hg4eHh4uHj4eTh5eHm4efh6OHp4erh6+Hs
4e3h7uHv4fDh8eHy4fPh9OH14fbh9+H44fnh+uH74fzh/eH+4f/iAOIB4gLiA+IE4gXiBuIH4gjiCeIK4gviDOIN4g7iD+IQ4hHiEuIT4hTiFeIW4hfiGOIZ
4hriG+Ic4h3iHuIf4iDiIeIi4iPiJOIl4ibiJ+Io4iniKuIr4iziLeIu4i/iMOIx4jLiM+I04jXiNuI34jjiOeI64jviPOI94j7iP+JA4kHiQuJD4kTiReJG
4kfiSOJJ4kriS+JM4k3iTuJP4lDiUeJS4lPiVOJV4lbiV+JY4lniWuJb4lziXeJe4l/iYOJh4mLiY+Jk4mXiZuJn4mjiaeJq4mvibOJt4m7ib+Jw4nHicuJz
4nTideJ24nfieOJ54nrie+J84n3ifuJ/4oDigeKC4oPihOKF4obih+KI4oniiuKL4ozijeKO4o/ikOKR4pLik+KU4pXiluKX4pjimeKa4pvinOKd4p7in+Kg
4qHiouKj4qTipeKm4qfiqOKp4qriq+Ks4q3iruKv4rDiseKy4rPitOK14rbit+K44rniuuK74rziveK+4r/iwOLB4sLiw+LE4sXixuLH4sjiyeLK4svizOLN
4s7iz+LQ4tHi0uLT4tTi1eLW4tfi2OLZ4tri2+Lc4t3i3uLf4uDi4eLi4uPi5OLl4ubi5+Lo4uni6uLr4uzi7eLu4u/i8OLx4vLi8+L04vXi9uL34vji+eL6
4vvi/OL94v7i/+MA4wHjAuMD4wTjBeMG4wfjCOMJ4wrjC+MM4w3jDuMP4xDjEeMS4xPjFOMV4xbjF+MY4xnjGuMb4xzjHeMe4x/jIOMh4yLjI+Mk4yXjJuMn
4yjjKeMq4yvjLOMt4y7jL+Mw4zHjMuMz4zTjNeM24zfjOOM54zrjO+M84z3jPuM/40DjQeNC40PjRONF40bjR+NI40njSuNL40zjTeNO40/jUONR41LjU+NU
41XjVuNX41jjWeNa41vjXONd417jX+Ng42HjYuNj42TjZeNm42fjaONp42rja+Ns423jbuNv43DjceNy43PjdON143bjd+N443njeuN743zjfeN+43/jgOOB
44Ljg+OE44XjhuOH44jjieOK44vjjOON447jj+OQ45HjkuOT45TjleOW45fjmOOZ45rjm+Oc453jnuOf46DjoeOi46PjpOOl46bjp+Oo46njquOr46zjreOu
46/jsOOx47Ljs+O047XjtuO347jjueO647vjvOO9477jv+PA48HjwuPD48TjxePG48fjyOPJ48rjy+PM483jzuPP49Dj0ePS49Pj1OPV49bj1+PY49nj2uPb
49zj3ePe49/j4OPh4+Lj4+Pk4+Xj5uPn4+jj6ePq4+vj7OPt4+7j7+Pw4/Hj8uPz4/Tj9eP24/fj+OP54/rj++P84/3j/uP/5ADkAeQC5APkBOQF5AbkB+QI
5AnkCuQL5AzkDeQO5A/kEOQR5BLkE+QU5BXkFuQX5BjkGeQa5BvkHOQd5B7kH+Qg5CHkIuQj5CTkJeQm5CfkKOQp5CrkK+Qs5C3kLuQv5DDkMeQy5DPkNOQ1
5DbkN+Q45DnkOuQ75DzkPeQ+5D/kQORB5ELkQ+RE5EXkRuRH5EjkSeRK5EvkTORN5E7kT+RQ5FHkUuRT5FTkVeRW5FfkWORZ5FrkW+Rc5F3kXuRf5GDkYeRi
5GPkZORl5GbkZ+Ro5GnkauRr5GzkbeRu5G/kcORx5HLkc+R05HXkduR35HjkeeR65HvkfOR95H7kf+SA5IHkguSD5ITkheSG5IfkiOSJ5Irki+SM5I3kjuSP
5JDkkeSS5JPklOSV5Jbkl+SY5JnkmuSb5JzkneSe5J/koOSh5KLko+Sk5KXkpuSn5KjkqeSq5KvkrOSt5K7kr+Sw5LHksuSz5LTkteS25LfkuOS55Lrku+S8
5L3kvuS/5MDkweTC5MPkxOTF5Mbkx+TI5MnkyuTL5MzkzeTO5M/k0OTR5NLk0+TU5NXk1uTX5Njk2eTa5Nvk3OTd5N7k3+Tg5OHk4uTj5OTk5eTm5Ofk6OTp
5Ork6+Ts5O3k7uTv5PDk8eTy5PPk9OT15Pbk9+T45Pnk+uT75Pzk/eT+5P/lAOUB5QLlA+UE5QXlBuUH5QjlCeUK5QvlDOUN5Q7lD+UQ5RHlEuUT5RTlFeUW
5RflGOUZ5RrlG+Uc5R3lHuUf5SDlIeUi5SPlJOUl5SblJ+Uo5SnlKuUr5SzlLeUu5S/lMOUx5TLlM+U05TXlNuU35TjlOeU65TvlPOU95T7lP+VA5UHlQuVD
5UTlReVG5UflSOVJ5UrlS+VM5U3lTuVP5VDlUeVS5VPlVOVV5VblV+VY5VnlWuVb5VzlXeVe5V/lYOVh5WLlY+Vk5WXlZuVn5WjlaeVq5WvlbOVt5W7lb+Vw
5XHlcuVz5XTldeV25XfleOV55Xrle+V85X3lfuV/5YDlgeWC5YPlhOWF5Yblh+WI5YnliuWL5YzljeWO5Y/lkOWR5ZLlk+WU5ZXlluWX5ZjlmeWa5ZvlnOWd
5Z7ln+Wg5aHlouWj5aTlpeWm5aflqOWp5arlq+Ws5a3lruWv5bDlseWy5bPltOW15bblt+W45bnluuW75bzlveW+5b/lwOXB5cLlw+XE5cXlxuXH5cjlyeXK
5cvlzOXN5c7lz+XQ5dHl0uXT5dTl1eXW5dfl2OXZ5drl2+Xc5d3l3uXf5eDl4eXi5ePl5OXl5ebl5+Xo5enl6uXr5ezl7eXu5e/l8OXx5fLl8+X05fXl9uX3
5fjl+eX65fvl/OX95f7l/+YA5gHmAuYD5gTmBeYG5gfmCOYJ5grmC+YM5g3mDuYP5hDmEeYS5hPmFOYV5hbmF+YY5hnmGuYb5hzmHeYe5h/mIOYh5iLmI+Yk
5iXmJuYn5ijmKeYq5ivmLOYt5i7mL+Yw5jHmMuYz5jTmNeY25jfmOOY55jrmO+Y85j3mPuY/5kDmQeZC5kPmROZF5kbmR+ZI5knmSuZL5kzmTeZO5k/mUOZR
5lLmU+ZU5lXmVuZX5ljmWeZa5lvmXOZd5l7mX+Zg5mHmYuZj5mTmZeZm5mfmaOZp5mrma+Zs5m3mbuZv5nDmceZy5nPmdOZ15nbmd+Z45nnmeuZ75nzmfeZ+
5n/mgOaB5oLmg+aE5oXmhuaH5ojmieaK5ovmjOaN5o7mj+aQ5pHmkuaT5pTmleaW5pfmmOaZ5prmm+ac5p3mnuaf5qDmoeai5qPmpOal5qbmp+ao5qnmquar
5qzmreau5q/msOax5rLms+a05rXmtua35rjmuea65rvmvOa95r7mv+bA5sHmwubD5sTmxebG5sfmyObJ5srmy+bM5s3mzubP5tDm0ebS5tPm1ObV5tbm1+bY
5tnm2ubb5tzm3ebe5t/m4Obh5uLm4+bk5uXm5ubn5ujm6ebq5uvm7Obt5u7m7+bw5vHm8ubz5vTm9eb25vfm+Ob55vrm++b85v3m/ub/5wDnAecC5wPnBOcF
5wbnB+cI5wnnCucL5wznDecO5w/nEOcR5xLnE+cU5xXnFucX5xjnGeca5xvnHOcd5x7nH+cg5yHnIucj5yTnJecm5yfnKOcp5yrnK+cs5y3nLucv5zDnMecy
5zPnNOc15zbnN+c45znnOuc75zznPec+5z/nQOdB50LnQ+dE50XnRudH50jnSedK50vnTOdN507nT+dQ51HnUudT51TnVedW51chcCFxIXIhcyF0IXUhdiF3
IXgheSFgIWEhYiFjIWQhZSFmIWchaCFp/+L/5P8H/wIyMSEWISEiNX6KiRyTSJKIhNxPyXC7ZjFoyJL5ZvtfRU4oTuFO/E8ATwNPOU9WT5JPik+aT5RPzVBA
UCJP/1AeUEZQcFBCUJRQ9FDYUUpRZFGdUb5R7FIVUpxSplLAUttTAFMHUyRTclOTU7JT3foOVJxUilSpVP9VhldZV2VXrFfIV8f6D/oQWJ5YslkLWVNZW1ld
WWNZpFm6W1ZbwHUvW9hb7FweXKZculz1XSddU/oRXUJdbV24Xbld0F8hXzRfZ1+3X95gXWCFYIpg3mDVYSBg8mERYTdhMGGYYhNipmP1ZGBknWTOZU5mAGYV
ZjtmCWYuZh5mJGZlZldmWfoSZnNmmWagZrJmv2b6Zw75KWdmZ7toUmfAaAFoRGjP+hNpaPoUaZhp4mowamtqRmpzan5q4mrka9ZsP2xcbIZsb2zabQRth21v
bZZtrG3Pbfht8m38bjluXG4nbjxuv2+Ib7Vv9XAFcAdwKHCFcKtxD3EEcVxxRnFH+hVxwXH+crFyvnMk+hZzd3O9c8lz1nPjc9J0B3P1dCZ0KnQpdC50YnSJ
dJ91AXVvdoJ2nHaedpt2pvoXd0ZSr3gheE54ZHh6eTD6GPoZ+hp5lPobeZt60Xrn+hx663ue+h19SH1cfbd9oH3WflJ/R3+h+h6DAYNig3+Dx4P2hEiEtIVT
hVmFa/ofhbD6IPohiAeI9YoSijeKeYqnir6K3/oiivaLU4t/jPCM9I0SjXb6I47P+iT6JZBnkN76JpEVkSeR2pHXkd6R7ZHukeSR5ZIGkhCSCpI6kkCSPJJO
klmSUZI5kmeSp5J3kniS55LXktmS0PonktWS4JLTkyWTIZL7+iiTHpL/kx2TApNwk1eTpJPGk96T+JQxlEWUSJWS+dz6KZadlq+XM5c7l0OXTZdPl1GXVZhX
mGX6KvormSf6LJmemk6a2Zrcm3WbcpuPm7Gbu5wAnXCda/otnhme0QAAALA=
"""
}
