//
//  MacCoreADI.swift
//  AnisetteKit
//
//  Swift wrapper around Apple's x86_64 macOS CoreADI running under Unicorn TCI.
//

import Foundation
import anisette_core

public struct MacCoreADIHeaders: Sendable, Equatable {
    public let machineID: Data
    public let oneTimePassword: Data
    public let routing: UInt64

    public init(machineID: Data, oneTimePassword: Data, routing: UInt64) {
        self.machineID = machineID
        self.oneTimePassword = oneTimePassword
        self.routing = routing
    }
}

public struct MacCoreADIProvisioningStart: Sendable, Equatable {
    public let cpim: Data
    public let session: UInt32

    public init(cpim: Data, session: UInt32) {
        self.cpim = cpim
        self.session = session
    }
}

public struct MacCoreADISyncResult: Sendable, Equatable {
    public let machineID: Data
    public let srm: Data

    public init(machineID: Data, srm: Data) {
        self.machineID = machineID
        self.srm = srm
    }
}

public final class MacCoreADI: @unchecked Sendable {
    private static let notProvisionedCode: Int32 = -45061
    private static let alreadyProvisionedCode: Int32 = -8

    private let lock = NSLock()
    private var handle: OpaquePointer?

    public init(image: Data, dispatchOffset: UInt64) throws {
        guard !image.isEmpty, dispatchOffset != 0 else {
            throw AnisetteError.macCoreADIError(reason: "CoreADI image or dispatch offset is invalid")
        }

        var opened: OpaquePointer?
        var error: UnsafeMutablePointer<CChar>?
        let status = image.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                return -1
            }
            return macadi_open(base, raw.count, dispatchOffset, &opened, &error)
        }
        defer { free_c_string(error) }

        guard status == 0, let opened else {
            throw Self.makeError(code: status, message: error)
        }
        self.handle = opened
    }

    deinit {
        if let handle {
            macadi_close(handle)
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let handle {
            macadi_close(handle)
            self.handle = nil
        }
    }

    public func setHostUUID(_ uuid: Data) throws {
        guard uuid.count == 16 else {
            throw AnisetteError.macCoreADIError(reason: "A host UUID must contain exactly 16 bytes")
        }
        try withLockedHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let status = uuid.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return macadi_set_host_uuid(handle, base, &error)
            }
            defer { free_c_string(error) }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
        }
    }

    public func storePut(name: String, data: Data) throws {
        guard !name.isEmpty, !name.contains("\0") else {
            throw AnisetteError.macCoreADIError(reason: "Invalid CoreADI store file name")
        }
        try withLockedHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let status = name.withCString { namePointer in
                data.withUnsafeBytes { raw -> Int32 in
                    macadi_store_put(
                        handle,
                        namePointer,
                        raw.bindMemory(to: UInt8.self).baseAddress,
                        raw.count,
                        &error
                    )
                }
            }
            defer { free_c_string(error) }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
        }
    }

    public func storeFiles() throws -> [(name: String, data: Data)] {
        try withLockedHandle { handle in
            var jsonPointer: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = macadi_store_files_json(handle, &jsonPointer, &error)
            defer {
                free_c_string(jsonPointer)
                free_c_string(error)
            }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
            guard let jsonPointer else {
                throw AnisetteError.macCoreADIError(reason: "Native store export returned no data")
            }

            struct WireFiles: Decodable {
                struct File: Decodable {
                    let name: String
                    let data: String
                }

                let files: [File]
            }

            let decoded = try JSONDecoder().decode(
                WireFiles.self,
                from: Data(String(cString: jsonPointer).utf8)
            )
            return try decoded.files.map { file in
                guard let bytes = Data(base64Encoded: file.data) else {
                    throw AnisetteError.macCoreADIError(
                        reason: "Native store export contained invalid base64 for \(file.name)"
                    )
                }
                return (name: file.name, data: bytes)
            }
        }
    }

    public func headers(dsID: Int64 = -2) throws -> MacCoreADIHeaders {
        try withLockedHandle { handle in
            var jsonPointer: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = macadi_headers_json(handle, dsID, &jsonPointer, &error)
            defer {
                free_c_string(jsonPointer)
                free_c_string(error)
            }
            if status != 0 {
                if status == Self.notProvisionedCode {
                    throw AnisetteError.macCoreADINotProvisioned
                }
                throw Self.makeError(code: status, message: error)
            }
            guard let jsonPointer else {
                throw AnisetteError.macCoreADIError(reason: "Native header request returned no data")
            }

            struct WireHeaders: Decodable {
                let mid: String
                let otp: String
                let routing: String
            }

            let decoded = try JSONDecoder().decode(
                WireHeaders.self,
                from: Data(String(cString: jsonPointer).utf8)
            )
            guard let mid = Data(base64Encoded: decoded.mid),
                  let otp = Data(base64Encoded: decoded.otp),
                  let routing = UInt64(decoded.routing) else {
                throw AnisetteError.macCoreADIError(reason: "Native header response was malformed")
            }
            return MacCoreADIHeaders(machineID: mid, oneTimePassword: otp, routing: routing)
        }
    }

    public func provisioningBegin(
        dsID: Int64 = -2,
        spim: Data
    ) throws -> MacCoreADIProvisioningStart {
        guard !spim.isEmpty else {
            throw AnisetteError.macCoreADIError(reason: "SPIM is empty")
        }
        return try withLockedHandle { handle in
            var jsonPointer: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = spim.withUnsafeBytes { raw -> Int32 in
                macadi_provisioning_begin_json(
                    handle,
                    dsID,
                    raw.bindMemory(to: UInt8.self).baseAddress,
                    raw.count,
                    &jsonPointer,
                    &error
                )
            }
            defer {
                free_c_string(jsonPointer)
                free_c_string(error)
            }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
            guard let jsonPointer else {
                throw AnisetteError.macCoreADIError(
                    reason: "Native provisioning start returned no data"
                )
            }

            struct WireStart: Decodable {
                let cpim: String
                let session: UInt32
            }

            let decoded = try JSONDecoder().decode(
                WireStart.self,
                from: Data(String(cString: jsonPointer).utf8)
            )
            guard let cpim = Data(base64Encoded: decoded.cpim), !cpim.isEmpty else {
                throw AnisetteError.macCoreADIError(
                    reason: "Native provisioning start returned invalid CPIM"
                )
            }
            return MacCoreADIProvisioningStart(cpim: cpim, session: decoded.session)
        }
    }

    public func provisioningFinish(
        dsID: Int64 = -2,
        session: UInt32,
        ptm: Data,
        tk: Data,
        routing: UInt64
    ) throws {
        try withLockedHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let status = ptm.withUnsafeBytes { ptmRaw -> Int32 in
                tk.withUnsafeBytes { tkRaw -> Int32 in
                    macadi_provisioning_finish(
                        handle,
                        dsID,
                        session,
                        ptmRaw.bindMemory(to: UInt8.self).baseAddress,
                        ptmRaw.count,
                        tkRaw.bindMemory(to: UInt8.self).baseAddress,
                        tkRaw.count,
                        routing,
                        &error
                    )
                }
            }
            defer { free_c_string(error) }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
        }
    }

    public func provisioningEnd(
        dsID: Int64 = -2,
        session: UInt32,
        ptm: Data,
        tk: Data
    ) throws {
        try withLockedHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let status = ptm.withUnsafeBytes { ptmRaw -> Int32 in
                tk.withUnsafeBytes { tkRaw -> Int32 in
                    macadi_provisioning_end(
                        handle,
                        dsID,
                        session,
                        ptmRaw.bindMemory(to: UInt8.self).baseAddress,
                        ptmRaw.count,
                        tkRaw.bindMemory(to: UInt8.self).baseAddress,
                        tkRaw.count,
                        &error
                    )
                }
            }
            defer { free_c_string(error) }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
        }
    }

    public func provisioningDestroy(session: UInt32) throws {
        try withLockedHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let status = macadi_session_destroy(handle, session, &error)
            defer { free_c_string(error) }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
        }
    }

    public func sync(dsID: Int64 = -2, sim: Data) throws -> MacCoreADISyncResult {
        guard !sim.isEmpty else {
            throw AnisetteError.macCoreADIError(reason: "SIM is empty")
        }
        return try withLockedHandle { handle in
            var jsonPointer: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = sim.withUnsafeBytes { raw -> Int32 in
                macadi_sync_json(
                    handle,
                    dsID,
                    raw.bindMemory(to: UInt8.self).baseAddress,
                    raw.count,
                    &jsonPointer,
                    &error
                )
            }
            defer {
                free_c_string(jsonPointer)
                free_c_string(error)
            }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
            guard let jsonPointer else {
                throw AnisetteError.macCoreADIError(
                    reason: "Native resync returned no data"
                )
            }

            struct WireSync: Decodable {
                let mid: String
                let srm: String
            }

            let decoded = try JSONDecoder().decode(
                WireSync.self,
                from: Data(String(cString: jsonPointer).utf8)
            )
            guard let mid = Data(base64Encoded: decoded.mid),
                  let srm = Data(base64Encoded: decoded.srm),
                  !mid.isEmpty,
                  !srm.isEmpty else {
                throw AnisetteError.macCoreADIError(
                    reason: "Native resync returned an empty MID or SRM"
                )
            }
            return MacCoreADISyncResult(machineID: mid, srm: srm)
        }
    }

    public func updateRouting(dsID: Int64 = -2, routing: UInt64) throws {
        try withLockedHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let status = macadi_update_routing(handle, dsID, routing, &error)
            defer { free_c_string(error) }
            if status != 0 {
                throw Self.makeError(code: status, message: error)
            }
        }
    }

    public static func gunzip(_ source: Data, maxOutput: Int = 64 * 1024 * 1024) throws -> Data {
        guard !source.isEmpty, maxOutput > 0 else {
            throw AnisetteError.gunzipFailed(reason: "Input or output limit is empty")
        }

        var output: UnsafeMutablePointer<UInt8>?
        var outputLength = 0
        var error: UnsafeMutablePointer<CChar>?
        let status = source.withUnsafeBytes { raw -> Int32 in
            macadi_gunzip(
                raw.bindMemory(to: UInt8.self).baseAddress,
                raw.count,
                maxOutput,
                &output,
                &outputLength,
                &error
            )
        }
        defer {
            free_c_string(error)
            if let output {
                macadi_free(UnsafeMutableRawPointer(output))
            }
        }

        guard status == 0 else {
            let message = error.map { String(cString: $0) } ?? "unknown zlib error"
            throw AnisetteError.gunzipFailed(reason: message)
        }
        guard let output, outputLength > 0 else {
            return Data()
        }
        return Data(bytes: output, count: outputLength)
    }

    private func withLockedHandle<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else {
            throw AnisetteError.macCoreADIError(reason: "CoreADI engine is closed")
        }
        return try body(handle)
    }

    private static func makeError(
        code: Int32,
        message: UnsafeMutablePointer<CChar>?
    ) -> AnisetteError {
        let detail = message.map { String(cString: $0) }
            ?? "native error \(code)"
        if code == notProvisionedCode {
            return .macCoreADINotProvisioned
        }
        if code == alreadyProvisionedCode {
            return .macCoreADIAlreadyProvisioned
        }
        if code <= -45001 {
            return .adiError(code: code, description: detail)
        }
        return .macCoreADIError(reason: detail)
    }
}
