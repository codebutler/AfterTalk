// ChatRoomService+Pictures.swift
// AfterTalkGUI
//
// Pictures in chat rooms: choosing one, looking at it, sending it, and what the windows keep to draw them.

import AfterTalkChat
import CImGui
import Foundation
import SwiftImGui

extension ChatRoomService {
    /// Lets the user look at a picture from a file before it is sent.
    func choosePicture(for window: ChatWindow) {
        PlatformBridge.chooseOpenURLsAsync(title: "Send Picture", prompt: "Choose") { [self] urls in
            if let url = urls.first { offerPicture(url, in: window) }
        }
    }

    func offerPicture(_ file: URL, in window: ChatWindow) {
        offerPicture(in: window) { try? Data(contentsOf: file, options: .mappedIfSafe) }
    }

    /// Opens a picture and shows it to the user, who then sends it or not.
    func offerPicture(in window: ChatWindow, _ read: @escaping @Sendable () -> Data?) {
        guard window.canSendPictures else {
            window.notice = window.phase == .joined ? "Pictures can only be sent in the Lobby and in the room of this computer." : ""
            return
        }
        window.notice = ""
        Task {
            // Not on the main actor, as a photo takes a moment.
            let picture = await Task.detached { () -> ChatPicture? in
                guard let data = read(), data.count <= ChatPicture.maxFileSize else { return nil }
                if let picture = ChatPicture(file: data) { return picture }
                guard let image = await PlatformBridge.decodeImageAsync(data) else { return nil }
                return ChatPicture(rgba: image.rgba, width: image.width, height: image.height)
            }.value
            guard window.isOpen else { return }
            guard let picture else { return window.notice = ChatServerError.invalidPicture.localizedDescription }
            window.ask(about: picture)
        }
    }

    /// Sends the picture that the user has looked at.
    func sendPicture(from window: ChatWindow) {
        guard let picture = window.draftPicture, window.canSendPictures else { return }
        let answered = window.answered
        window.answered = nil
        window.notice = ""
        Task {
            do {
                if window.isLobby {
                    guard let lobby = window.lobby else { throw LobbyService.Problem.isOff }
                    return try await lobby.post(picture, about: answered?.line ?? 0)
                }
                guard let server else { throw ChatServerError.notRunning }
                try await server.visit(showing: picture, about: answered?.line ?? 0)
                await refresh()
            } catch {
                window.notice = "Not sent: \(Self.message(error))"
            }
        }
    }

    /// Shows a picture of a stranger in the Lobby, which the user has asked for.
    func showPicture(of line: UInt32, in window: ChatWindow) {
        guard let lobby = window.lobby else { return }
        window.notice = "Getting the picture..."
        Task {
            do {
                try await lobby.showPicture(of: line)
                window.notice = ""
            } catch {
                window.notice = Self.message(error)
            }
        }
    }

    /// A sunset over the sea.
    static var demoPicture: ChatPicture {
        let (width, height) = (480, 300)
        var rgba: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let (fx, fy) = (Double(x), Double(y)), horizon = 190.0
                var color = (r: 255 - fy * 0.25, g: 120 + fy * 0.55, b: 150 - fy * 0.45)
                let distance = ((fx - 300) * (fx - 300) + (fy - 165) * (fy - 165)).squareRoot()
                if distance < 46 { color = (255, 236, 150) }
                if fy >= horizon {
                    let wave = sin(fy * fy / 90 + sin(fx / 23) * 2) * 18
                    color = (40 + wave, 70 + wave, 130 + wave)
                    if abs(fx - 300 + wave * 2) < 16 + (fy - horizon) * 0.35 { color = (250, 190 + wave, 110) }
                }
                let hill = 196 - 52 * exp(-(fx - 70) * (fx - 70) / 5200) - 26 * exp(-(fx - 185) * (fx - 185) / 2600)
                if fy > hill, fy < horizon + 4 { color = (46, 34, 62) }
                rgba += [color.r, color.g, color.b, 255].map { UInt8(max(0, min(255, $0))) }
            }
        }
        // The numbers fit.
        return ChatPicture(rgba: rgba, width: width, height: height)!
    }
}

extension ChatWindow {
    /// Rooms of others take none: GlobalTalk Chat's protocol has no pictures.
    var takesPictures: Bool { isOwn || isLobby }
    var canSendPictures: Bool { phase == .joined && takesPictures }

    /// The picture of a line on the screen. Call it while a window is drawn.
    func texture(of line: UInt32) -> ImTextureID? {
        if let texture = textures[line] { return texture }
        guard let picture = pictures[line] else { return nil }
        let texture = QuickLookController.uploadRGBATexture(picture.rgba, width: picture.size.width, height: picture.size.height)
        textures[line] = texture
        return texture
    }

    func ask(about picture: ChatPicture) {
        closeDraftPicture()
        draftPicture = picture
        draftTexture = QuickLookController.uploadRGBATexture(picture.rgba, width: picture.size.width, height: picture.size.height)
        asksPicture = true
    }

    func closeDraftPicture() {
        if let draftTexture { Self.destroy(draftTexture) }
        (draftPicture, draftTexture) = (nil, nil)
    }

    /// Later, as the frame that is drawn now can still need it.
    static func destroy(_ texture: ImTextureID) {
        DeferredActionQueue.shared.enqueue { CImGui_DestroyTexture(texture) }
    }
}
