// PacketDecoder+AFP.swift
// AppleTalkCore
//
// AFP command dissector with credential redaction (Inside AppleTalk 2nd Ed., Ch. 13; AFP 2.1–3.x).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    // MARK: - AFP Command Dissector (with Password Redaction)

    struct AFPCommandDecoded {
        let summary: String
        let details: [(field: String, value: String)]
        let redactedRanges: [Range<Int>]
    }

    /// Dissect an AFP command block inside ASP `Command` / `Write` (Ch. 13 & AFP 2.1–3.x),
    /// recording exact byte ranges inside `rawPayload` for sensitive auth material (`FPLogin`,
    /// `FPLoginCont`, `FPLoginExt`, `FPChangePassword`, `FPOpenVol` volume password) so hex dumps
    /// mask credentials as `**`.
    static func decodeAFPCommand(_ afp: Data, baseOffset: Int) -> AFPCommandDecoded {
        guard !afp.isEmpty else {
            return AFPCommandDecoded(summary: "AFP (empty)", details: [], redactedRanges: [])
        }
        let s = afp.startIndex
        let code = afp[s]
        let name = afpCommandName(code) ?? "AFP(\(code))"
        var details: [(field: String, value: String)] = [
            ("AFP Command", "\(name) (\(code))"),
        ]
        var redacted: [Range<Int>] = []

        switch code {
        case 18: // FPLogin: cmd(1), afpVersion(pstr), uam(pstr), userAuthInfo...
            var offset = 1
            let version = readPascalString(afp, offset: &offset)
            let uam = readPascalString(afp, offset: &offset)
            if let version { details.append(("AFP Version", version)) }
            if let uam { details.append(("AFP UAM", uam)) }

            let authStart = offset
            if let uam {
                let uamLower = uam.lowercased()
                if uamLower == "no user authent" {
                    details.append(("AFP Auth", "Guest (No User Authent)"))
                    return AFPCommandDecoded(
                        summary: "FPLogin (\(version ?? "?"), Guest)",
                        details: details,
                        redactedRanges: []
                    )
                } else if uamLower.contains("cleartxt") {
                    if let user = readPascalString(afp, offset: &offset) {
                        details.append(("AFP User", user))
                        if offset % 2 != 0 && offset < afp.count { offset += 1 }
                        if offset < afp.count {
                            redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                            details.append(("AFP Password", "<redacted>"))
                        }
                        return AFPCommandDecoded(
                            summary: "FPLogin (\(version ?? "?"), \(uam), user=\(user), password=<redacted>)",
                            details: details,
                            redactedRanges: redacted
                        )
                    }
                } else if let user = readPascalString(afp, offset: &offset) {
                    details.append(("AFP User", user))
                    if offset < afp.count {
                        redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                        details.append(("AFP Auth Info", "<redacted (\(afp.count - offset) bytes)>"))
                    }
                    return AFPCommandDecoded(
                        summary: "FPLogin (\(version ?? "?"), \(uam), user=\(user))",
                        details: details,
                        redactedRanges: redacted
                    )
                }
            }
            // Fallback: conservatively redact all remaining bytes after UAM (or after cmd byte)
            let redactFrom = min(authStart, afp.count)
            if redactFrom < afp.count {
                redacted.append((baseOffset + redactFrom)..<(baseOffset + afp.count))
                details.append(("AFP Auth Info", "<redacted>"))
            }
            return AFPCommandDecoded(
                summary: "FPLogin (\(uam ?? "auth redacted"))",
                details: details,
                redactedRanges: redacted
            )

        case 19: // FPLoginCont: cmd(1), pad(1), id(2), authData...
            if afp.count >= 4 {
                let contID = (UInt16(afp[s + 2]) << 8) | UInt16(afp[s + 3])
                details.append(("Continuation ID", "\(contID)"))
            }
            if afp.count > 4 {
                redacted.append((baseOffset + 4)..<(baseOffset + afp.count))
                details.append(("AFP Auth Data", "<redacted (\(afp.count - 4) bytes)>"))
            }
            return AFPCommandDecoded(
                summary: "FPLoginCont (<redacted>)",
                details: details,
                redactedRanges: redacted
            )

        case 63: // FPLoginExt: cmd(1), pad(1), flags(2), afpVersion(pstr), uam(pstr), user(typed), path(typed), pad, authInfo...
            var offset = 4
            if afp.count >= 4 {
                let version = readPascalString(afp, offset: &offset)
                let uam = readPascalString(afp, offset: &offset)
                if let version { details.append(("AFP Version", version)) }
                if let uam { details.append(("AFP UAM", uam)) }
                let user = readAFPTypedString(afp, offset: &offset)
                _ = readAFPTypedString(afp, offset: &offset) // directory service path
                if let user, !user.isEmpty { details.append(("AFP User", user)) }
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
                if offset < afp.count {
                    redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                    details.append(("AFP Auth Info", "<redacted (\(afp.count - offset) bytes)>"))
                }
                let uamSummary = uam ?? "?"
                return AFPCommandDecoded(
                    summary: "FPLoginExt (\(version ?? "?"), \(uamSummary)\(user.map { ", user=\($0)" } ?? ""))",
                    details: details,
                    redactedRanges: redacted
                )
            }
            if afp.count > 1 {
                redacted.append((baseOffset + 1)..<(baseOffset + afp.count))
                details.append(("AFP Auth Info", "<redacted>"))
            }
            return AFPCommandDecoded(summary: "FPLoginExt (<redacted>)", details: details, redactedRanges: redacted)

        case 36: // FPChangePassword: cmd(1), pad(1), uam(pstr), pad, user(pstr), pad, old/new passwords...
            var offset = 2
            var uam: String?
            var user: String?
            if afp.count >= 2 {
                uam = readPascalString(afp, offset: &offset)
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
                user = readPascalString(afp, offset: &offset)
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
            }
            if let uam { details.append(("AFP UAM", uam)) }
            if let user { details.append(("AFP User", user)) }
            let redactStart = min(offset, afp.count)
            if redactStart < afp.count {
                redacted.append((baseOffset + redactStart)..<(baseOffset + afp.count))
                details.append(("AFP Passwords", "<redacted>"))
            }
            return AFPCommandDecoded(
                summary: "FPChangePassword (\(user.map { "user=\($0), " } ?? "")passwords=<redacted>)",
                details: details,
                redactedRanges: redacted
            )

        case 24: // FPOpenVol: cmd(1), pad(1), bitmap(2), volName(pstr), [pad, password(8B)]
            var offset = 4
            var volName: String?
            if afp.count >= 4 {
                let bitmap = (UInt16(afp[s + 2]) << 8) | UInt16(afp[s + 3])
                details.append(("Volume Bitmap", "0x\(bitmap.hex(4))"))
                volName = readPascalString(afp, offset: &offset)
                if let volName { details.append(("Volume Name", volName)) }
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
                if offset < afp.count {
                    redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                    details.append(("Volume Password", "<redacted>"))
                }
            }
            let pwdNote = redacted.isEmpty ? "" : ", password=<redacted>"
            return AFPCommandDecoded(
                summary: "FPOpenVol(\"\(volName ?? "?")\"\(pwdNote))",
                details: details,
                redactedRanges: redacted
            )

        case 43, 67: // FPCatSearch (AFP 2.1+, p. 26) / FPCatSearchExt (AFP 3.0+):
            // cmd(1), pad(1), volID(2), reqMatches(4), reserved(4), catPos(16), fileBmp(2), dirBmp(2), reqBmp(4), specs...
            if afp.count >= 36 {
                let volID = (UInt16(afp[s + 2]) << 8) | UInt16(afp[s + 3])
                let reqMatches = (UInt32(afp[s + 4]) << 24)
                    | (UInt32(afp[s + 5]) << 16)
                    | (UInt32(afp[s + 6]) << 8)
                    | UInt32(afp[s + 7])
                let isFresh = afp[s + 12] == 0 && afp[s + 13] == 0
                let fileBmp = (UInt16(afp[s + 28]) << 8) | UInt16(afp[s + 29])
                let dirBmp = (UInt16(afp[s + 30]) << 8) | UInt16(afp[s + 31])
                let reqBmp = (UInt32(afp[s + 32]) << 24)
                    | (UInt32(afp[s + 33]) << 16)
                    | (UInt32(afp[s + 34]) << 8)
                    | UInt32(afp[s + 35])
                let partial = (reqBmp & 0x8000_0000) != 0
                details.append(("Volume ID", "\(volID)"))
                details.append(("Req Matches", "\(reqMatches)"))
                details.append(("CatPosition", isFresh ? "Initial (new search)" : "Continuation"))
                details.append(("File Result Bitmap", "0x\(fileBmp.hex(4))"))
                details.append(("Dir Result Bitmap", "0x\(dirBmp.hex(4))"))
                details.append(("Request Bitmap", "0x\(reqBmp.hex(8))\(partial ? " (partial name)" : "")"))
                return AFPCommandDecoded(
                    summary: "\(name)(vol=\(volID), max=\(reqMatches), req=0x\(reqBmp.hex(8))\(isFresh ? "" : ", cont"))",
                    details: details,
                    redactedRanges: []
                )
            }
            return AFPCommandDecoded(summary: "\(name) (\(afp.count)B)", details: details, redactedRanges: [])

        default:
            return AFPCommandDecoded(
                summary: "\(name) (\(afp.count)B)",
                details: details,
                redactedRanges: []
            )
        }
    }

    /// Standard AFP command name lookup (AFP 2.1 / 2.2 / 3.x).
    public static func afpCommandName(_ code: UInt8) -> String? {
        switch code {
        case 1:  return "FPByteRangeLock"
        case 2:  return "FPCloseVol"
        case 3:  return "FPCloseDir"
        case 4:  return "FPCloseFork"
        case 5:  return "FPCopyFile"
        case 6:  return "FPCreateDir"
        case 7:  return "FPCreateFile"
        case 8:  return "FPDelete"
        case 9:  return "FPEnumerate"
        case 10: return "FPFlush"
        case 11: return "FPFlushFork"
        case 14: return "FPGetForkParms"
        case 15: return "FPGetSrvrInfo"
        case 16: return "FPGetSrvrParms"
        case 17: return "FPGetVolParms"
        case 18: return "FPLogin"
        case 19: return "FPLoginCont"
        case 20: return "FPLogout"
        case 21: return "FPMapID"
        case 22: return "FPMapName"
        case 23: return "FPMoveAndRename"
        case 24: return "FPOpenVol"
        case 25: return "FPOpenDir"
        case 26: return "FPOpenFork"
        case 27: return "FPRead"
        case 28: return "FPRename"
        case 29: return "FPSetDirParms"
        case 30: return "FPSetFileParms"
        case 31: return "FPSetForkParms"
        case 32: return "FPSetVolParms"
        case 33: return "FPWrite"
        case 34: return "FPGetFileDirParms"
        case 35: return "FPSetFileDirParms"
        case 36: return "FPChangePassword"
        case 37: return "FPGetUserInfo"
        case 38: return "FPGetSrvrMsg"
        case 39: return "FPCreateID"
        case 40: return "FPDeleteID"
        case 41: return "FPResolveID"
        case 42: return "FPExchangeFiles"
        case 43: return "FPCatSearch"
        case 48: return "FPOpenDT"
        case 49: return "FPCloseDT"
        case 51: return "FPGetIcon"
        case 52: return "FPGetIconInfo"
        case 53: return "FPAddAPPL"
        case 54: return "FPRmvAPPL"
        case 55: return "FPGetAPPL"
        case 56: return "FPAddComment"
        case 57: return "FPRmvComment"
        case 58: return "FPGetComment"
        case 59: return "FPByteRangeLockExt"
        case 60: return "FPReadExt"
        case 61: return "FPWriteExt"
        case 63: return "FPLoginExt"
        case 64: return "FPGetSessionToken"
        case 65: return "FPDisconnectOldSession"
        case 66: return "FPEnumerateExt"
        case 67: return "FPCatSearchExt"
        case 68: return "FPEnumerateExt2"
        case 76: return "FPSpotlightRPC"
        case 78: return "FPSyncDir"
        case 79: return "FPSyncFork"
        case 122: return "FPZzzzz"
        default: return nil
        }
    }

}
