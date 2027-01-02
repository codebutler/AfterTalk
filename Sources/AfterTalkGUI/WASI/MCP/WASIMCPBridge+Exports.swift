// WASIMCPBridge+Exports.swift
// AfterTalkGUI
//
// WebMCP (`document.modelContext`) C-ABI exports called by the page.

#if os(WASI)

import Foundation
import HostPolledExecutor

// MARK: - WebMCP (`document.modelContext`) C-ABI Exports

/// Writes the UTF-8 JSON array of registered AfterTalk MCP tools (name, description,
/// JSON Schema `inputSchema`, annotations) into `outPtr`.
///
/// Sizing convention:
/// - Pass `outPtr == nil` or `outCap == 0` to query the exact required byte length.
/// - Pass a buffer with `outCap >= requiredLen` to copy the JSON and receive the byte count.
/// - Returns `-1` if uninitialized or if a non-zero `outCap` is smaller than required.
@_expose(wasm, "aftertalk_mcp_tools_json")
@_cdecl("aftertalk_mcp_tools_json")
func aftertalk_mcp_tools_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard wasiRuntimeReady else { return -1 }
    let data = MainActor.assumeIsolated {
        WASIMCPBridge.shared.toolsJSONData()
    }
    if outPtr == nil || outCap <= 0 {
        return Int32(data.count)
    }
    guard data.count <= Int(outCap), let outPtr else { return -1 }
    data.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: data.count)
    }
    return Int32(data.count)
}

/// Starts an asynchronous AfterTalk MCP tool call against the live WASI virtual AppleTalk
/// services and returns a positive `callId` handle for polling via `aftertalk_mcp_call_poll`.
/// Returns `-1` if the runtime is uninitialized or `nameLen <= 0`.
/// `isPage` is not 0 for the demo's own features, see ``WASIMCPBridge/Caller``.
@_expose(wasm, "aftertalk_mcp_call_start")
@_cdecl("aftertalk_mcp_call_start")
func aftertalk_mcp_call_start(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ argsPtr: UnsafeRawPointer?,
    _ argsLen: Int32,
    _ clientPtr: UnsafeRawPointer?,
    _ clientLen: Int32,
    _ isPage: Int32
) -> Int32 {
    guard wasiRuntimeReady, nameLen > 0 else { return -1 }
    let name = wasiUTF8String(namePtr, nameLen)
    let argsJSON = wasiUTF8String(argsPtr, argsLen)
    let clientName = wasiUTF8String(clientPtr, clientLen)
    guard !name.isEmpty else { return -1 }
    let callID = MainActor.assumeIsolated {
        WASIMCPBridge.shared.startCall(
            toolName: name, argsJSON: argsJSON, clientName: clientName, caller: isPage != 0 ? .page : .agent
        )
    }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    return callID
}

/// Tells AfterTalk that the caller stopped waiting for `callID`, so a call that has not started yet
/// never does. Its result is dropped.
@_expose(wasm, "aftertalk_mcp_call_abandon")
@_cdecl("aftertalk_mcp_call_abandon")
func aftertalk_mcp_call_abandon(_ callID: Int32) {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated { WASIMCPBridge.shared.abandonCall(id: callID) }
}

/// Polls an in-flight WebMCP tool call started with `aftertalk_mcp_call_start`.
///
/// Return value semantics:
/// - `0`: call is still running asynchronously
/// - `> 0`: call finished; when `outPtr == nil` or `outCap == 0`, returns the exact required
///   UTF-8 JSON byte length (without consuming the result); when `outCap >= byteLen`, copies
///   the JSON result into `outPtr`, releases the completed buffer, and returns `byteLen`
/// - `-1`: unknown `callId` or uninitialized runtime
/// - `-2`: non-zero `outCap` was smaller than the completed result length (result retained)
@_expose(wasm, "aftertalk_mcp_call_poll")
@_cdecl("aftertalk_mcp_call_poll")
func aftertalk_mcp_call_poll(
    _ callID: Int32,
    _ outPtr: UnsafeMutableRawPointer?,
    _ outCap: Int32
) -> Int32 {
    guard wasiRuntimeReady else { return -1 }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    let wantsCopy = (outPtr != nil && outCap > 0)
    let cap = Int(outCap)
    let outcome: (code: Int32, data: Data?) = MainActor.assumeIsolated {
        guard let state = WASIMCPBridge.shared.peekCall(id: callID) else {
            return (-1, nil)
        }
        guard let data = state else {
            return (0, nil)
        }
        if !wantsCopy {
            return (Int32(data.count), nil)
        }
        guard data.count <= cap else {
            return (-2, nil)
        }
        guard let consumed = WASIMCPBridge.shared.consumeCall(id: callID) else {
            return (-1, nil)
        }
        return (Int32(consumed.count), consumed)
    }
    if let payload = outcome.data, let outPtr {
        payload.withUnsafeBytes { src in
            guard let base = src.baseAddress else { return }
            outPtr.copyMemory(from: base, byteCount: payload.count)
        }
    }
    return outcome.code
}

/// Notifies WASI whether the host browser exposed `document.modelContext` (WebMCP) and
/// how many tools were registered, updating AfterTalk's **MCP Activity** window status live.
@_expose(wasm, "aftertalk_mcp_set_browser_status")
@_cdecl("aftertalk_mcp_set_browser_status")
func aftertalk_mcp_set_browser_status(
    _ available: Int32,
    _ registeredCount: Int32,
    _ apiVariantPtr: UnsafeRawPointer?,
    _ apiVariantLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let variant = wasiUTF8String(apiVariantPtr, apiVariantLen)
    MainActor.assumeIsolated {
        wasiAppState?.mcpService.updateBrowserWebMCPStatus(
            supported: available != 0,
            registeredCount: Int(registeredCount),
            apiVariant: variant
        )
    }
}

/// Opens and focuses AfterTalk's **MCP Activity** window on `@MainActor`.
@_expose(wasm, "aftertalk_open_mcp_activity")
@_cdecl("aftertalk_open_mcp_activity")
func aftertalk_open_mcp_activity() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        if let app = wasiAppState { app.openActivityWindow(of: app.mcpService) }
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

#endif
