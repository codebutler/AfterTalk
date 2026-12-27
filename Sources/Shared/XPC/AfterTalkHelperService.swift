// AfterTalkHelperService.swift
// AfterTalk
//
// The helper daemon's Mach service name, shared by every XPC client.

/// Mach service name of the AfterTalkHelper daemon (the `MachServices` key in
/// `Sources/AfterTalkHelper/com.codebutler.aftertalk.helper.plist`).
///
/// This lived in `AfterTalkHelperProtocol.swift` until that file was removed
/// in the XPC I/O refactor (#23); its users were not.
public let AfterTalkHelperServiceName = "com.codebutler.aftertalk.helper"
