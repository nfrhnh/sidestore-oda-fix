//
//  SideSignTests.swift
//  SideSignTests
//
//  Created by Magesh K on 30/08/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Testing
import Foundation
@testable import SideSign
import CodeSignKit
import GSACryptoKit

@Suite("SideSign Core Tests")
struct SideSignTests {

    @Test
    func deviceInitializationAndFiltering() throws {
        let device = Device(name: "My iPhone", identifier: "00008030-001234567890ABCD", type: .iPhone)
        #expect(device.name == "My iPhone")
        #expect(device.identifier == "00008030-001234567890ABCD")
        #expect(device.type == .iPhone)
    }

    @Test
    func certificateRequestCSRGeneration() throws {
        let request = try CertificateRequest(machineName: "TestMac")
        #expect(!request.csrData.isEmpty)
        #expect(!request.privateKey.isEmpty)
        #expect(request.machineName == "TestMac")
    }

    @Test
    func developerPortalSingleton() throws {
        let portal = DeveloperPortal.shared
        #expect(portal.baseURL == Constants.URLs.developerServicesBase)
        #expect(portal.servicesBaseURL == Constants.URLs.developerServicesV1Base)
    }

    @Test
    func archiveStoreRoundtrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("test_store.zip")
        let writer = try Archive.Writer.create(at: zipURL)
        writer.setCompressLevel(0) // Store

        let testContent = "Hello from SideSign Archive Store!".data(using: .utf8)!
        try writer.writeFile(path: "test.txt", data: testContent, permissions: 0o644)
        try writer.writeFile(path: "bin/tool", data: testContent, permissions: 0o755)
        try writer.close()

        let reader = try Archive.Reader.open(at: zipURL)
        let entries = try reader.entries()
        #expect(entries.count == 2)

        let filenames = Set(entries.map(\.filename))
        #expect(filenames.contains("test.txt"))
        #expect(filenames.contains("bin/tool"))

        for entry in entries {
            if entry.filename == "bin/tool" {
                #expect(entry.posixPermissions == 0o755)
            } else if entry.filename == "test.txt" {
                #expect(entry.posixPermissions == 0o644)
            }
        }

        try reader.goToFirstFile()
        let readData = try reader.readCurrentFile()
        #expect(readData == testContent)
    }

    @Test
    func archiveDeflateRoundtrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("test_deflate.zip")
        let writer = try Archive.Writer.create(at: zipURL)
        writer.setCompressLevel(1) // Deflate fastest

        let repeatedText = String(repeating: "SideStore high-performance libdeflate compression test ", count: 100)
        let testContent = repeatedText.data(using: .utf8)!
        try writer.writeFile(path: "compressed.txt", data: testContent, permissions: 0o644)
        try writer.close()

        let reader = try Archive.Reader.open(at: zipURL)
        let entries = try reader.entries()
        #expect(entries.count == 1)
        #expect(entries.first?.filename == "compressed.txt")
        #expect(entries.first?.compressionMethod == 8)

        try reader.goToFirstFile()
        let decompressed = try reader.readCurrentFile()
        #expect(decompressed == testContent)
    }

    @Test
    func trustedPhoneNumbersParseStringAndNumericIDs() {
        let portal = DeveloperPortal.shared
        let payload: [String: any Sendable] = [
            "trustedPhoneNumbers": [
                ["id": "2", "numberWithDialCode": "+86 •••• 1234"] as [String: any Sendable],
                ["id": 3, "lastTwoDigits": "56"] as [String: any Sendable]
            ]
        ]

        let numbers = portal.parseTrustedPhoneNumbers(from: payload)
        #expect(numbers.map(\.id) == ["2", "3"])
        #expect(numbers[0].number == "+86 •••• 1234")
        #expect(numbers[1].number == "••56")
    }

    @Test
    func trustedPhoneNumbersParseNestedAndSingleShapes() {
        let portal = DeveloperPortal.shared
        let nested: [String: any Sendable] = [
            "Status": [
                "trustedPhoneNumbers": [
                    ["id": 7, "numberWithDialCode": "+1 •••-•••-7890"] as [String: any Sendable]
                ]
            ] as [String: any Sendable]
        ]
        let single: [String: any Sendable] = [
            "phoneNumber": [
                "id": 9,
                "obfuscatedNumber": "+44 •••• 9999"
            ] as [String: any Sendable]
        ]

        #expect(portal.parseTrustedPhoneNumbers(from: nested).map(\.id) == ["7"])
        #expect(portal.parseTrustedPhoneNumbers(from: single).map(\.id) == ["9"])
        #expect(portal.parseTrustedPhoneNumbers(from: single).first?.number == "+44 •••• 9999")
    }

    @Test
    func phoneIDResolutionNeverFallsBackToOne() {
        let portal = DeveloperPortal.shared
        let known = [TrustedPhoneNumber(id: "7", number: "Phone 7")]

        #expect(portal.resolvedPhoneID(requested: "", known: []) == nil)
        #expect(portal.resolvedPhoneID(requested: "   ", known: []) == nil)
        #expect(portal.resolvedPhoneID(requested: nil, known: []) == nil)
        #expect(portal.resolvedPhoneID(requested: nil, known: known) == "7")
        #expect(portal.resolvedPhoneID(requested: " 2 ", known: known) == "2")
    }

    @Test
    func phoneChallengePrefersRequestedPushMode() {
        let portal = DeveloperPortal.shared
        let challenge: [String: any Sendable] = [
            "trustedPhoneNumbers": [
                ["id": 3, "pushMode": "voice"] as [String: any Sendable],
                ["id": 2, "pushMode": "sms"] as [String: any Sendable]
            ]
        ]

        #expect(portal.preferredPhoneID(from: challenge, mode: "sms") == "2")
        #expect(portal.preferredPhoneID(from: challenge, mode: "voice") == "3")
    }

    @Test
    func probeChallengeReturnsTheRealPhoneID() {
        let portal = DeveloperPortal.shared
        let challenge: [String: any Sendable] = [
            "mode": "sms",
            "type": "verification",
            "authenticationType": "hsa2",
            "trustedPhoneNumbers": [
                ["id": 2, "pushMode": "sms", "numberWithDialCode": "+1 •••-•••-1234"] as [String: any Sendable]
            ],
            "trustedPhoneNumber": [
                "id": 2,
                "pushMode": "sms",
                "numberWithDialCode": "+1 •••-•••-1234"
            ] as [String: any Sendable],
            "securityCode": ["length": 6] as [String: any Sendable]
        ]

        #expect(portal.preferredPhoneID(from: challenge, mode: "sms") == "2")
        #expect(portal.parseTrustedPhoneNumbers(from: challenge).map(\.id) == ["2"])
    }

    @Test
    func serviceErrorParsingHandlesJSONAndPlistShapes() {
        let portal = DeveloperPortal.shared
        let json: [String: any Sendable] = [
            "serviceErrors": [
                ["code": "-28248", "message": "unavailable"] as [String: any Sendable]
            ]
        ]
        let plist: [String: any Sendable] = [
            "Status": ["ec": -21669, "em": "bad code"] as [String: any Sendable]
        ]

        #expect(portal.parseServiceError(from: json)?.code == -28248)
        #expect(portal.parseServiceError(from: json)?.message == "unavailable")
        #expect(portal.parseServiceError(from: plist)?.code == -21669)
        #expect(portal.parseServiceError(from: plist)?.message == "bad code")
    }

    @Test
    func grandSlamKeepsAnisetteModelAndUsesCurrentOS() {
        let source = "<MacBookPro13,2> <Mac OS X;13.1;22C65> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        #expect(
            Constants.ClientInfo.grandSlamClientInfo(from: source)
                == "<MacBookPro13,2> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        )
        #expect(Constants.GrandSlam.userAgent == "akd/1.0 CFNetwork/1404.0.5 Darwin/22.3.0")
        #expect(Constants.URLs.authOptions.absoluteString == "https://gsa.apple.com/auth")
        #expect(Constants.URLs.phoneVerify.absoluteString == "https://gsa.apple.com/auth/verify/phone")
        #expect(Constants.URLs.phoneSecurityCodeJSON.absoluteString == "https://gsa.apple.com/auth/verify/phone/securitycode")
    }

    @Test
    func clientInfoRewritesOnlyTheOSAndKeepsTheModel() {
        let remote = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        #expect(
            Constants.ClientInfo.grandSlamClientInfo(from: remote)
                == "<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        )
        #expect(
            Constants.ClientInfo.xcodeClientInfo(from: remote)
                == "<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AOSKit/282 (com.apple.dt.Xcode/3594.4.19)>"
        )
    }
}
