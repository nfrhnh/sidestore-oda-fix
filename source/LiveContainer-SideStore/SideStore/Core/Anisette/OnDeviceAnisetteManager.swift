//
//  OnDeviceAnisetteManager.swift
//  SideStore
//
//  Created by Magesh K on 18/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import AnisetteKit
import SideSign

public actor OnDeviceAnisetteManager {
    public static let shared = OnDeviceAnisetteManager()

    private nonisolated let baseDirectory: URL
    private nonisolated let macODAProvider: MacODAProvider

    private init() {
        let baseDir: URL
        if let sharedDir = FileManager.default.altstoreSharedDirectory {
            baseDir = sharedDir.appendingPathComponent(AppConstants.Anisette.hiddenBaseDirectoryName, isDirectory: true)
        } else {
            baseDir = FileManager.default.applicationSupportDirectory
                .appendingPathComponent(AppConstants.Anisette.appSupportSubdirectory, isDirectory: true)
                .appendingPathComponent(AppConstants.Anisette.hiddenBaseDirectoryName, isDirectory: true)
        }
        self.baseDirectory = baseDir
        self.macODAProvider = MacODAProvider(baseDirectory: baseDir)
    }

    public nonisolated var baseAnisetteDirectory: URL? {
        baseDirectory
    }

    public nonisolated var librariesDirectory: URL? {
        macODAProvider.librariesDirectory
    }

    public nonisolated var provisioningDirectory: URL? {
        macODAProvider.provisioningDirectory
    }

    public func isReady() async -> Bool {
        await macODAProvider.isReady()
    }

    public func fetchAnisetteData() async throws -> ALTAnisetteData {
        debugLog("[OnDeviceAnisetteManager] [Fetch] Generating macOS CoreADI headers...")
        DeveloperPortal.shared.resyncHandler = { [provider = macODAProvider] sim in
            try await provider.answerResync(simBase64: sim)
        }
        let anisetteData = try await macODAProvider.fetchAnisetteData()
        debugLog("[OnDeviceAnisetteManager] [Fetch] Generated macOS CoreADI headers successfully.")
        return anisetteData
    }

    public func answerResync(simBase64: String) async throws -> ALTAnisetteData {
        debugLog("[OnDeviceAnisetteManager] [Resync] Answering Apple anisette resync challenge...")
        let anisetteData = try await macODAProvider.answerResync(simBase64: simBase64)
        debugLog("[OnDeviceAnisetteManager] [Resync] Generated fresh macOS CoreADI headers.")
        return anisetteData
    }

    public func reset() async throws {
        debugLog("[OnDeviceAnisetteManager] [Reset] Clearing macOS CoreADI identity and store...")
        try await macODAProvider.resetProvisioningState()
        debugLog("[OnDeviceAnisetteManager] [Reset] Cleared macOS CoreADI identity and store.")
    }
}
