//
//  MacCoreADIFetcher.swift
//  SideSign
//
//  Downloads Apple's x86_64 macOS CoreADI from the pinned iTunes 12.8.3 payload and extracts the
//  x86_64 Mach-O slice. Nothing is written until both the installer payload and the extracted
//  library match their pinned SHA-256 values.
//

import Foundation
import Crypto
import AnisetteKit

enum MacCoreADIFetcher {
    static let libraryFileName = "CoreADI-4.19-x86_64"

    // The _vdfut768ig dispatcher offset in the pinned x86_64 slice.
    static let dispatchOffset: UInt64 = 0x979A0

    private static let dmgURL = URL(
        string: "https://secure-appldnld.apple.com/itunes12/"
            + "041-56365-20210413-79A5AC6D-6B0A-46EC-B399-5A381183E3BE/iTunes12.8.3.dmg"
    )!
    private static let payloadOffset: Int64 = 184_678_769
    private static let payloadLength = 3_471_595
    private static let payloadSHA256 =
        "8a6c068c95036326eb2d2885fa60912ed0f7229d0939ae92934a70a3bb6cf025"
    private static let coreADISHA256 =
        "2eafc3c79c7f41a8afbfbeaaf23ee5dab5ad5bda55ec8e54dbc0ddf1d20ce630"
    private static let coreADILength = 1_676_560
    private static let frameworkPath =
        "System/Library/PrivateFrameworks/CoreADI.framework/Versions/A/CoreADI"
    private static let cpuTypeX8664: UInt32 = 0x01000007
    private static let fatMagic: UInt32 = 0xCAFEBABE

    static func ensureLibrary(at target: URL) async throws -> Data {
        if let existing = try? Data(contentsOf: target),
           matchesExpectedLibrary(existing) {
            return existing
        }

        let payload = try await fetchPayload()
        let library = try extract(payload: payload)
        try MacODAStorage.writeAtomic(library, to: target)
        return library
    }

    static func matchesExpectedLibrary(_ data: Data) -> Bool {
        data.count == coreADILength && sha256Hex(data) == coreADISHA256
    }

    private static func fetchPayload() async throws -> Data {
        var request = URLRequest(url: dmgURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 120
        let rangeEnd = payloadOffset + Int64(payloadLength) - 1
        request.setValue("bytes=\(payloadOffset)-\(rangeEnd)", forHTTPHeaderField: "Range")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw AnisetteError.macCoreADIDownloadFailed(
                "Could not reach Apple's installer server: \(error.localizedDescription)"
            )
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 206 else {
            throw AnisetteError.macCoreADIDownloadFailed(
                "Apple returned HTTP \(status) to the range request; expected 206 Partial Content"
            )
        }
        guard data.count == payloadLength else {
            throw AnisetteError.macCoreADIDownloadFailed(
                "Expected \(payloadLength) payload bytes, received \(data.count)"
            )
        }
        return data
    }

    static func extract(payload: Data) throws -> Data {
        let payloadHash = sha256Hex(payload)
        guard payloadHash == payloadSHA256 else {
            throw AnisetteError.sha256Mismatch(expected: payloadSHA256, actual: payloadHash)
        }

        let cpio: Data
        do {
            cpio = try MacCoreADI.gunzip(payload, maxOutput: 64 * 1024 * 1024)
        } catch {
            throw AnisetteError.macCoreADIInvalid(
                "Could not decompress the installer payload: \(error.localizedDescription)"
            )
        }

        let framework = try fileFromCPIO(cpio, wanted: frameworkPath)
        let library = try sliceMachO(framework, cpuType: cpuTypeX8664)
        guard library.count == coreADILength else {
            throw AnisetteError.macCoreADIInvalid(
                "Unexpected x86_64 CoreADI size: \(library.count) bytes"
            )
        }
        let libraryHash = sha256Hex(library)
        guard libraryHash == coreADISHA256 else {
            throw AnisetteError.sha256Mismatch(expected: coreADISHA256, actual: libraryHash)
        }
        return library
    }

    private static func fileFromCPIO(_ data: Data, wanted: String) throws -> Data {
        let headerLength = 76
        var offset = 0

        while offset + headerLength <= data.count {
            let magic = String(
                data: data[offset..<(offset + 6)],
                encoding: .ascii
            )
            guard magic == "070707" else {
                throw AnisetteError.macCoreADIInvalid(
                    "Installer payload is not an odc cpio archive at offset \(offset)"
                )
            }

            let nameSize = try octal(
                data,
                offset: offset + 59,
                length: 6
            )
            let fileSize = try octal(
                data,
                offset: offset + 65,
                length: 11
            )
            let nameStart = offset + headerLength
            guard nameSize >= 1,
                  nameSize <= UInt64(data.count - nameStart) else {
                throw AnisetteError.macCoreADIInvalid(
                    "Truncated cpio entry at offset \(offset)"
                )
            }

            let nameLength = Int(nameSize)
            let nameData = data[nameStart..<(nameStart + nameLength - 1)]
            guard let rawName = String(data: nameData, encoding: .utf8) else {
                throw AnisetteError.macCoreADIInvalid(
                    "Cpio entry has a non-UTF-8 name at offset \(offset)"
                )
            }

            let dataStart = nameStart + nameLength
            guard fileSize <= UInt64(data.count - dataStart) else {
                throw AnisetteError.macCoreADIInvalid(
                    "Truncated cpio data for \(rawName)"
                )
            }
            if rawName == "TRAILER!!!" {
                break
            }

            let name = rawName.hasPrefix("./") ? String(rawName.dropFirst(2)) : rawName
            let size = Int(fileSize)
            if name == wanted && size > 0 {
                return Data(data[dataStart..<(dataStart + size)])
            }
            offset = dataStart + size
        }

        throw AnisetteError.macCoreADIInvalid(
            "\(wanted) is missing from the installer payload"
        )
    }

    private static func octal(
        _ data: Data,
        offset: Int,
        length: Int
    ) throws -> UInt64 {
        guard offset >= 0, length > 0, offset + length <= data.count else {
            throw AnisetteError.macCoreADIInvalid("Truncated cpio octal field")
        }
        var value: UInt64 = 0
        for index in offset..<(offset + length) {
            let byte = data[index]
            guard byte >= 0x30, byte <= 0x37 else {
                throw AnisetteError.macCoreADIInvalid(
                    "Invalid octal field in cpio header"
                )
            }
            let digit = UInt64(byte - 0x30)
            let (shifted, overflow1) = value.multipliedReportingOverflow(by: 8)
            let (sum, overflow2) = shifted.addingReportingOverflow(digit)
            guard !overflow1, !overflow2 else {
                throw AnisetteError.macCoreADIInvalid("Cpio field overflows 64 bits")
            }
            value = sum
        }
        return value
    }

    private static func sliceMachO(_ fat: Data, cpuType: UInt32) throws -> Data {
        guard fat.count >= 8, bigEndianUInt32(fat, at: 0) == fatMagic else {
            throw AnisetteError.macCoreADIInvalid(
                "CoreADI framework is not a universal Mach-O binary"
            )
        }
        let count = bigEndianUInt32(fat, at: 4)
        for index in 0..<Int(count) {
            let entry = 8 + index * 20
            guard entry + 20 <= fat.count else { break }
            guard bigEndianUInt32(fat, at: entry) == cpuType else { continue }

            let offset = Int(bigEndianUInt32(fat, at: entry + 8))
            let size = Int(bigEndianUInt32(fat, at: entry + 12))
            guard offset >= 0,
                  size >= 0,
                  offset <= fat.count,
                  size <= fat.count - offset else {
                throw AnisetteError.macCoreADIInvalid(
                    "CoreADI x86_64 slice lies outside the framework file"
                )
            }
            return Data(fat[offset..<(offset + size)])
        }
        throw AnisetteError.macCoreADIInvalid(
            "CoreADI framework contains no x86_64 slice"
        )
    }

    private static func bigEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
