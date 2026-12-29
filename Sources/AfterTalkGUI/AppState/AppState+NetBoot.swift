// AppState+NetBoot.swift
// AfterTalkGUI
//
// NetBoot settings navigation and folder picker helpers on AppState.

import Foundation
import SwiftImGui

extension AppState {
    /// Open Settings directly to the Classic Mac NetBoot tab (tab index 7).
    func openNetBootSettingsWindow() {
        netBootService.rescanImages()
        openSettingsWindow(tab: 7)
    }

    /// Open (or focus) the dedicated Classic Mac NetBoot Activity monitor window.
    func openNetBootActivityWindow() {
        showNetBootActivity = true
        SetWindowFocus.now(AfterTalkWindowID.netBootActivity)
    }

    /// Present the native OS directory picker to choose the NetBoot images root folder.
    func chooseNetBootImagesDirectory() {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Choose NetBoot Images Folder",
            prompt: "Choose",
            canChooseFiles: false,
            canChooseDirectories: true,
            allowsMultipleSelection: false
        ) { [weak self] urls in
            if let self, let folder = urls.first {
                self.netBootService.imagesDirectory = folder.path
                self.netBootService.persistConfig()
                self.netBootService.rescanImages()
            }
        }
    }

    /// Present the native OS directory picker to choose the Apple II `a2boot` boot files folder.
    func chooseNetBootApple2BootDirectory() {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Choose Apple II Boot Files Folder",
            prompt: "Choose",
            canChooseFiles: false,
            canChooseDirectories: true,
            allowsMultipleSelection: false
        ) { [weak self] urls in
            if let self, let folder = urls.first {
                self.netBootService.apple2BootDirectory = folder.path
                self.netBootService.persistConfig()
                self.netBootService.rescanImages()
            }
        }
    }

    /// Present the native OS directory picker to choose the Apple II ProDOS / GS/OS AFP volume folder.
    func chooseNetBootApple2VolumeDirectory() {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Choose Apple II ProDOS / GS/OS Volume Folder",
            prompt: "Choose",
            canChooseFiles: false,
            canChooseDirectories: true,
            allowsMultipleSelection: false
        ) { [weak self] urls in
            if let self, let folder = urls.first {
                self.netBootService.apple2AFPVolumeDirectory = folder.path
                self.netBootService.persistConfig()
            }
        }
    }
}
