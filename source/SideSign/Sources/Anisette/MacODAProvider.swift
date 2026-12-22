//
//  MacODAProvider.swift
//  SideSign
//
//  On-device Anisette backed by Apple's own macOS x86_64 CoreADI running under Unicorn TCI.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import AnisetteKit

protocol MacODAEngine: AnyObject, Sendable {
    func setHostUUID(_ uuid: Data) throws
    func storePut(name: String, data: Data) throws
    func storeFiles() throws -> [(name: String, data: Data)]
    func headers(dsID: Int64) throws -> MacCoreADIHeaders
    func provisioningBegin(dsID: Int64, spim: Data) throws -> MacCoreADIProvisioningStart
    func provisioningEnd(dsID: Int64, session: UInt32, ptm: Data, tk: Data) throws
    func provisioningDestroy(session: UInt32) throws
    func sync(dsID: Int64, sim: Data) throws -> MacCoreADISyncResult
    func updateRouting(dsID: Int64, routing: UInt64) throws
    func close()
}

extension MacCoreADI: MacODAEngine {}

struct MacODAHTTPResponse: Sendable {
    let data: Data
    let statusCode: Int
}

typealias MacODATransport = @Sendable (URLRequest) async throws -> MacODAHTTPResponse
typealias MacODALibraryLoader = @Sendable (URL) async throws -> Data
typealias MacODAEngineFactory = @Sendable (Data, UInt64) throws -> any MacODAEngine

private struct MacODAIdentity: Codable, Equatable, Sendable {
    var deviceID: String
    var localUserUUID: String
    var hostUUID: String
    var serial: String
    var routing: UInt64
    var provisionedAt: UInt64

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case localUserUUID = "local_user_uuid"
        case hostUUID = "host_uuid"
        case serial
        case routing
        case provisionedAt = "provisioned_at"
    }

    static func generate() -> MacODAIdentity {
        var generator = SystemRandomNumberGenerator()
        let deviceSuffix = randomHex(bytes: 8, uppercase: true, using: &generator)
        let localUser = randomHex(bytes: 16, uppercase: true, using: &generator)
        let host = randomHex(bytes: 16, uppercase: false, using: &generator)
        let alphabet = Array("0123456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let serialSuffix = String(
            (0..<9).map { _ in alphabet.randomElement(using: &generator)! }
        )
        return MacODAIdentity(
            deviceID: "00006000-\(deviceSuffix)",
            localUserUUID: localUser,
            hostUUID: host,
            serial: "C02\(serialSuffix)",
            routing: 0,
            provisionedAt: 0
        )
    }

    func provisioned(routing: UInt64, atMillis: UInt64) -> MacODAIdentity {
        var copy = self
        copy.routing = routing
        copy.provisionedAt = atMillis
        return copy
    }

    private static func randomHex(
        bytes: Int,
        uppercase: Bool,
        using generator: inout SystemRandomNumberGenerator
    ) -> String {
        let digits = Array(uppercase ? "0123456789ABCDEF" : "0123456789abcdef")
        var output = ""
        output.reserveCapacity(bytes * 2)
        for _ in 0..<bytes {
            let byte = UInt8.random(in: UInt8.min...UInt8.max, using: &generator)
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0F)])
        }
        return output
    }
}

private enum MacProvisioningFailure: Error {
    case alreadyProvisioned
    case unauthorized(String)
    case rateLimited(String)
    case resyncRequired(String)
    case pendingSession(String)
    case failed(String)
}

private struct MacURLBag {
    let start: URL
    let finish: URL
    let sync: URL?
}

public actor MacODAProvider {
    public nonisolated let baseDirectory: URL

    private nonisolated let rootDirectory: URL
    private nonisolated let storeDirectory: URL
    private nonisolated let libraryURL: URL
    private nonisolated let identityURL: URL
    private nonisolated let transport: MacODATransport
    private nonisolated let libraryLoader: MacODALibraryLoader
    private nonisolated let engineFactory: MacODAEngineFactory

    private var inFlightFetch: Task<AnisetteData, Error>?
    private var cachedURLBag: MacURLBag?

    private static let dsID: Int64 = -2
    private static let lookupURL = URL(
        string: "https://gsa.apple.com/grandslam/GsService2/lookup"
    )!
    private static let clientInfo = AnisetteConstants.defaultClientInfo
    private static let provisioningUserAgent = AnisetteConstants.defaultUserAgent
    private static let startRequestBody =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        + "<plist version=\"1.0\"><dict>"
        + "<key>Header</key><dict/><key>Request</key><dict/>"
        + "</dict></plist>"

    private static let defaultTransport: MacODATransport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return MacODAHTTPResponse(
            data: data,
            statusCode: (response as? HTTPURLResponse)?.statusCode ?? -1
        )
    }

    private static let defaultLibraryLoader: MacODALibraryLoader = { url in
        try await MacCoreADIFetcher.ensureLibrary(at: url)
    }

    private static let defaultEngineFactory: MacODAEngineFactory = { image, offset in
        try MacCoreADI(image: image, dispatchOffset: offset)
    }

    public init(baseDirectory: URL) {
        self.init(
            baseDirectory: baseDirectory,
            transport: Self.defaultTransport,
            libraryLoader: Self.defaultLibraryLoader,
            engineFactory: Self.defaultEngineFactory
        )
    }

    init(
        baseDirectory: URL,
        transport: @escaping MacODATransport,
        libraryLoader: @escaping MacODALibraryLoader,
        engineFactory: @escaping MacODAEngineFactory
    ) {
        self.baseDirectory = baseDirectory
        let root = baseDirectory.appendingPathComponent("macadi", isDirectory: true)
        self.rootDirectory = root
        self.storeDirectory = root.appendingPathComponent("store", isDirectory: true)
        self.libraryURL = root
            .appendingPathComponent("libraries", isDirectory: true)
            .appendingPathComponent(MacCoreADIFetcher.libraryFileName)
        self.identityURL = root.appendingPathComponent("identity.json")
        self.transport = transport
        self.libraryLoader = libraryLoader
        self.engineFactory = engineFactory
    }

    public nonisolated var librariesDirectory: URL {
        rootDirectory.appendingPathComponent("libraries", isDirectory: true)
    }

    public nonisolated var provisioningDirectory: URL {
        storeDirectory
    }

    public func isReady() async -> Bool {
        guard let image = try? Data(contentsOf: libraryURL),
              MacCoreADIFetcher.matchesExpectedLibrary(image),
              let identity = try? loadStoredIdentity(),
              identity.provisionedAt > 0,
              let files = try? loadStoreFiles(),
              !files.isEmpty else {
            return false
        }
        return true
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        if let active = inFlightFetch {
            return try await active.value
        }

        let task = Task { try await self.performFetch() }
        inFlightFetch = task
        defer { inFlightFetch = nil }
        return try await task.value
    }

    public func answerResync(simBase64: String) async throws -> AnisetteData {
        let trimmed = simBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sim = Data(base64Encoded: trimmed), !sim.isEmpty else {
            throw AnisetteError.macResyncFailed(
                "Apple returned an invalid X-Apple-I-MD-DATA value"
            )
        }

        let image = try await libraryLoader(libraryURL)
        let identity = try loadStoredIdentity()
        guard identity.provisionedAt > 0 else {
            throw AnisetteError.macResyncFailed(
                "The on-device Mac identity has not been provisioned"
            )
        }
        let storedFiles = try loadStoreFiles()
        guard !storedFiles.isEmpty else {
            throw AnisetteError.macResyncFailed(
                "The on-device CoreADI store is missing"
            )
        }
        let engine = try openEngine(
            image: image,
            identity: identity,
            storeFiles: storedFiles
        )
        defer { engine.close() }

        let synced: MacCoreADISyncResult
        do {
            synced = try engine.sync(dsID: Self.dsID, sim: sim)
        } catch {
            throw AnisetteError.macResyncFailed(
                "CoreADI Synchronize failed: \(error.localizedDescription)"
            )
        }

        let bag: MacURLBag
        do {
            bag = try await loadURLBag(identity: identity)
        } catch let failure as MacProvisioningFailure {
            throw mapResyncFailure(failure)
        }
        guard let syncURL = bag.sync else {
            throw AnisetteError.macResyncFailed(
                "Apple URL bag did not contain midSyncMachine"
            )
        }

        var syncRequest: [String: Any] = [
            "srm": synced.srm.base64EncodedString(),
            "X-Apple-I-MD-M": synced.machineID.base64EncodedString()
        ]
        if identity.routing != 0 {
            syncRequest["X-Apple-I-MD-RINFO"] = NSNumber(value: identity.routing)
        }
        let bodyData = try PropertyListSerialization.data(
            fromPropertyList: [
                "Header": [String: Any](),
                "Request": syncRequest
            ],
            format: .xml,
            options: 0
        )

        var request = URLRequest(url: syncURL)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        applyProvisioningHeaders(&request, identity: identity, includeClientTime: true)

        let data: Data
        do {
            data = try await sendProvisioningRequest(
                request,
                endpoint: "Apple midSyncMachine"
            )
        } catch let failure as MacProvisioningFailure {
            throw mapResyncFailure(failure)
        }

        let response = try responseDictionary(from: data, endpoint: "midSyncMachine")
        guard let status = response["Status"] as? [String: Any] else {
            throw AnisetteError.macResyncFailed(
                "midSyncMachine response did not contain Status"
            )
        }
        guard let ec = intValue(status["ec"]) else {
            throw AnisetteError.macResyncFailed(
                "midSyncMachine response did not contain a numeric Status.ec"
            )
        }
        guard ec == 0 else {
            let em = status["em"] as? String ?? "unknown error"
            throw AnisetteError.macResyncFailed(
                "Apple rejected resync (ec \(ec): \(em))"
            )
        }

        let newRouting = response["X-Apple-I-MD-RINFO"].flatMap(uint64Value)
        if let newRouting {
            do {
                try engine.updateRouting(dsID: Self.dsID, routing: newRouting)
            } catch {
                throw AnisetteError.macResyncFailed(
                    "CoreADI SetIDMSRouting failed: \(error.localizedDescription)"
                )
            }
        }

        let headers: MacCoreADIHeaders
        do {
            headers = try engine.headers(dsID: Self.dsID)
        } catch {
            throw AnisetteError.macResyncFailed(
                "CoreADI could not generate headers after resync: \(error.localizedDescription)"
            )
        }

        let updatedFiles = try engine.storeFiles()
        try saveStoreFiles(updatedFiles)

        var updatedIdentity = identity
        if let newRouting {
            updatedIdentity.routing = newRouting
        }
        if updatedIdentity.routing != headers.routing {
            updatedIdentity.routing = headers.routing
        }
        try saveIdentity(updatedIdentity)

        return makeAnisetteData(headers: headers, identity: updatedIdentity)
    }

    private func performFetch() async throws -> AnisetteData {
        let image = try await libraryLoader(libraryURL)
        let identity = try loadOrCreateIdentity()

        if let existing = try generateHeaders(image: image, identity: identity) {
            return makeAnisetteData(headers: existing.headers, identity: existing.identity)
        }

        do {
            let provisioned: MacODAIdentity
            if identity.provisionedAt > 0 {
                debugLog("[MacODAProvider] Provisioned CoreADI store is missing or unreadable; generating a fresh Mac identity")
                let fresh = try replaceWithFreshIdentity()
                provisioned = try await provisionWithRecovery(image: image, identity: fresh)
            } else {
                provisioned = try await provisionWithRecovery(image: image, identity: identity)
            }
            return try await generateHeadersAfterProvisioning(image: image, identity: provisioned)
        } catch let failure as MacProvisioningFailure {
            throw mapProvisioningFailure(failure)
        }
    }

    private func replaceWithFreshIdentity() throws -> MacODAIdentity {
        try clearStore()
        let identity = MacODAIdentity.generate()
        try saveIdentity(identity)
        debugLog("[MacODAProvider] Generated a fresh on-device Mac identity")
        return identity
    }

    private func provisionWithRecovery(
        image: Data,
        identity: MacODAIdentity
    ) async throws -> MacODAIdentity {
        var current = identity
        var retriedAlreadyProvisioned = false
        var retriedUnauthorized = false
        var retriedPendingSession = false

        while true {
            do {
                return try await provisionOnce(image: image, identity: current)
            } catch MacProvisioningFailure.alreadyProvisioned {
                guard !retriedAlreadyProvisioned else {
                    throw MacProvisioningFailure.alreadyProvisioned
                }
                retriedAlreadyProvisioned = true
                debugLog("[MacODAProvider] Apple reports this device id was already provisioned; generating a fresh Mac identity")
                current = try replaceWithFreshIdentity()
            } catch MacProvisioningFailure.unauthorized(let reason) {
                guard !retriedUnauthorized else {
                    throw MacProvisioningFailure.unauthorized(reason)
                }
                retriedUnauthorized = true
                debugLog("[MacODAProvider] Apple rejected provisioning with HTTP 401 (\(reason)); discarding this identity and retrying once with a fresh Mac identity")
                cachedURLBag = nil
                current = try replaceWithFreshIdentity()
            } catch let error as AnisetteKit.AnisetteError where Self.isPendingSessionError(error) {
                guard !retriedPendingSession else {
                    throw MacProvisioningFailure.pendingSession(error.localizedDescription)
                }
                retriedPendingSession = true
                debugLog("[MacODAProvider] CoreADI reported a pending provisioning session (-45063); discarding this identity and retrying once with a fresh Mac identity")
                current = try replaceWithFreshIdentity()
            } catch let failure as MacProvisioningFailure {
                throw failure
            }
        }
    }

    private func generateHeadersAfterProvisioning(
        image: Data,
        identity: MacODAIdentity
    ) async throws -> AnisetteData {
        guard let generated = try generateHeaders(image: image, identity: identity) else {
            throw AnisetteError.macProvisioningFailed(
                "CoreADI accepted provisioning but still reports the machine as not provisioned"
            )
        }
        return makeAnisetteData(headers: generated.headers, identity: generated.identity)
    }

    private func generateHeaders(
        image: Data,
        identity: MacODAIdentity
    ) throws -> (headers: MacCoreADIHeaders, identity: MacODAIdentity)? {
        let storedFiles = try loadStoreFiles()
        let engine = try openEngine(
            image: image,
            identity: identity,
            storeFiles: storedFiles
        )
        defer { engine.close() }

        do {
            let headers = try engine.headers(dsID: Self.dsID)
            let updatedFiles = try engine.storeFiles()
            try saveStoreFiles(updatedFiles)

            var updatedIdentity = identity
            var identityChanged = false
            if updatedIdentity.routing != headers.routing {
                updatedIdentity.routing = headers.routing
                identityChanged = true
            }
            if updatedIdentity.provisionedAt == 0 {
                updatedIdentity.provisionedAt = Self.nowMillis()
                identityChanged = true
            }
            if identityChanged {
                try saveIdentity(updatedIdentity)
            }
            return (headers, updatedIdentity)
        } catch AnisetteKit.AnisetteError.macCoreADINotProvisioned {
            return nil
        }
    }

    private func provisionOnce(
        image: Data,
        identity: MacODAIdentity
    ) async throws -> MacODAIdentity {
        let existingStore = try loadStoreFiles()
        let engine = try openEngine(
            image: image,
            identity: identity,
            storeFiles: existingStore
        )
        defer { engine.close() }
        var pendingSession: UInt32?

        do {
            let endpoints = try await loadURLBag(identity: identity)
            let spim = try await fetchSPIM(
                identity: identity,
                startURL: endpoints.start
            )
            let started: MacCoreADIProvisioningStart
            do {
                started = try engine.provisioningBegin(
                    dsID: Self.dsID,
                    spim: spim
                )
            } catch AnisetteKit.AnisetteError.macCoreADIAlreadyProvisioned {
                throw MacProvisioningFailure.alreadyProvisioned
            }
            pendingSession = started.session

            let grant = try await fetchPTMTK(
                identity: identity,
                finishURL: endpoints.finish,
                cpim: started.cpim
            )
            try engine.provisioningEnd(
                dsID: Self.dsID,
                session: started.session,
                ptm: grant.ptm,
                tk: grant.tk
            )
            pendingSession = nil

            // Persist the store as soon as ProvisioningEnd succeeds. A later routing failure
            // must not destroy a session that has already ended.
            let filesAfterEnd = try engine.storeFiles()
            try saveStoreFiles(filesAfterEnd)

            do {
                try engine.updateRouting(dsID: Self.dsID, routing: grant.routing)
            } catch {
                throw MacProvisioningFailure.failed(
                    "CoreADI SetIDMSRouting failed: \(error.localizedDescription)"
                )
            }
            let files = try engine.storeFiles()
            try saveStoreFiles(files)

            let completed = identity.provisioned(
                routing: grant.routing,
                atMillis: Self.nowMillis()
            )
            try saveIdentity(completed)
            debugLog("[MacODAProvider] Provisioning completed with Apple CoreADI")
            return completed
        } catch {
            if let session = pendingSession {
                try? engine.provisioningDestroy(session: session)
            }
            throw error
        }
    }

    private func openEngine(
        image: Data,
        identity: MacODAIdentity,
        storeFiles: [(name: String, data: Data)]
    ) throws -> any MacODAEngine {
        guard let hostUUID = dataFromHex(identity.hostUUID), hostUUID.count == 16 else {
            throw AnisetteError.macIdentityInvalid("host_uuid is not valid hex")
        }
        let engine = try engineFactory(image, MacCoreADIFetcher.dispatchOffset)
        do {
            try engine.setHostUUID(hostUUID)
            for file in storeFiles {
                guard file.name != "adi.pb",
                      !file.name.hasSuffix(".partial") else {
                    continue
                }
                try engine.storePut(name: file.name, data: file.data)
            }
            return engine
        } catch {
            engine.close()
            throw error
        }
    }

    private func makeAnisetteData(
        headers: MacCoreADIHeaders,
        identity: MacODAIdentity
    ) -> AnisetteData {
        let localUserBytes = Data(identity.localUserUUID.utf8)
        return AnisetteData(
            machineID: headers.machineID.base64EncodedString(),
            oneTimePassword: headers.oneTimePassword.base64EncodedString(),
            localUserID: localUserBytes.base64EncodedString(),
            routingInfo: String(headers.routing),
            deviceID: identity.deviceID,
            serialNumber: identity.serial,
            clientInfo: Self.clientInfo,
            userAgent: Self.provisioningUserAgent,
            clientTime: Self.utcTimestamp(Date()),
            locale: "en_US",
            timeZone: "UTC"
        )
    }

    // MARK: - Apple provisioning service

    private func loadURLBag(
        identity: MacODAIdentity
    ) async throws -> MacURLBag {
        if let cachedURLBag {
            return cachedURLBag
        }

        var request = URLRequest(url: Self.lookupURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        applyProvisioningHeaders(&request, identity: identity, includeClientTime: false)

        let data = try await sendProvisioningRequest(request, endpoint: "Apple lookup")
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let urls = plist["urls"] as? [String: Any],
              let startString = urls["midStartProvisioning"] as? String,
              let finishString = urls["midFinishProvisioning"] as? String,
              let start = URL(string: startString, relativeTo: Self.lookupURL)?.absoluteURL,
              let finish = URL(string: finishString, relativeTo: Self.lookupURL)?.absoluteURL else {
            throw MacProvisioningFailure.failed(
                "Apple URL bag did not contain both provisioning endpoints"
            )
        }
        let sync = (urls["midSyncMachine"] as? String)
            .flatMap { URL(string: $0, relativeTo: Self.lookupURL)?.absoluteURL }
        let bag = MacURLBag(start: start, finish: finish, sync: sync)
        cachedURLBag = bag
        return bag
    }

    private func fetchSPIM(
        identity: MacODAIdentity,
        startURL: URL
    ) async throws -> Data {
        var request = URLRequest(url: startURL)
        request.httpMethod = "POST"
        request.httpBody = Data(Self.startRequestBody.utf8)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        applyProvisioningHeaders(&request, identity: identity, includeClientTime: true)

        let data = try await sendProvisioningRequest(
            request,
            endpoint: "Apple midStartProvisioning"
        )
        let response = try responseDictionary(from: data, endpoint: "midStartProvisioning")
        guard let spimString = response["spim"] as? String,
              let spim = Data(
                base64Encoded: spimString.trimmingCharacters(in: .whitespacesAndNewlines)
              ),
              !spim.isEmpty else {
            throw MacProvisioningFailure.failed(
                "midStartProvisioning response contained no usable spim"
            )
        }
        return spim
    }

    private func fetchPTMTK(
        identity: MacODAIdentity,
        finishURL: URL,
        cpim: Data
    ) async throws -> (ptm: Data, tk: Data, routing: UInt64) {
        let body =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
            + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
            + "<plist version=\"1.0\"><dict>"
            + "<key>Header</key><dict/>"
            + "<key>Request</key><dict><key>cpim</key><string>"
            + cpim.base64EncodedString()
            + "</string></dict></dict></plist>"

        var request = URLRequest(url: finishURL)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        applyProvisioningHeaders(&request, identity: identity, includeClientTime: true)

        let data = try await sendProvisioningRequest(
            request,
            endpoint: "Apple midFinishProvisioning"
        )
        let response = try responseDictionary(from: data, endpoint: "midFinishProvisioning")
        guard let ptmString = response["ptm"] as? String,
              let tkString = response["tk"] as? String,
              let ptm = Data(
                base64Encoded: ptmString.trimmingCharacters(in: .whitespacesAndNewlines)
              ),
              let tk = Data(
                base64Encoded: tkString.trimmingCharacters(in: .whitespacesAndNewlines)
              ),
              !ptm.isEmpty,
              !tk.isEmpty else {
            throw MacProvisioningFailure.failed(
                "midFinishProvisioning response contained no usable ptm/tk"
            )
        }

        let routing: UInt64
        if let rawRouting = response["X-Apple-I-MD-RINFO"] {
            guard let parsed = uint64Value(rawRouting) else {
                throw MacProvisioningFailure.failed(
                    "midFinishProvisioning returned a non-numeric X-Apple-I-MD-RINFO"
                )
            }
            routing = parsed
        } else {
            routing = 0
        }
        return (ptm, tk, routing)
    }

    private func applyProvisioningHeaders(
        _ request: inout URLRequest,
        identity: MacODAIdentity,
        includeClientTime: Bool
    ) {
        request.setValue(Self.provisioningUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(identity.deviceID, forHTTPHeaderField: "X-Mme-Device-Id")
        request.setValue(Self.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(identity.localUserUUID, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue("Setup", forHTTPHeaderField: "X-Apple-Client-App-Name")
        request.setValue(identity.serial, forHTTPHeaderField: "X-Apple-I-SRL-NO")
        if includeClientTime {
            request.setValue(
                Self.utcTimestamp(Date()),
                forHTTPHeaderField: "X-Apple-I-Client-Time"
            )
        }
    }

    private func sendProvisioningRequest(
        _ request: URLRequest,
        endpoint: String
    ) async throws -> Data {
        let response: MacODAHTTPResponse
        do {
            response = try await transport(request)
        } catch {
            throw MacProvisioningFailure.failed(
                "\(endpoint) failed: \(error.localizedDescription)"
            )
        }

        let status = response.statusCode
        let appleCode = appleStatusErrorCode(from: response.data)
        let detail = appleCode.map { " (ec \($0))" } ?? ""
        if status == 433 || appleCode == -29002 {
            throw MacProvisioningFailure.alreadyProvisioned
        }
        if status == 429 {
            throw MacProvisioningFailure.rateLimited(
                "\(endpoint) returned HTTP 429\(detail)"
            )
        }
        if status == 401 {
            throw MacProvisioningFailure.unauthorized(
                "\(endpoint) returned HTTP 401\(detail)"
            )
        }
        if status == 434 || appleCode == -22421 {
            throw MacProvisioningFailure.resyncRequired(
                "\(endpoint) returned HTTP \(status)\(detail)"
            )
        }
        guard status == 200 else {
            throw MacProvisioningFailure.failed(
                "\(endpoint) returned HTTP \(status)\(detail)"
            )
        }
        return response.data
    }

    private func responseDictionary(
        from data: Data,
        endpoint: String
    ) throws -> [String: Any] {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            )
        } catch {
            throw MacProvisioningFailure.failed(
                "\(endpoint) returned an unreadable plist: \(error.localizedDescription)"
            )
        }
        guard let root = plist as? [String: Any],
              let response = root["Response"] as? [String: Any] else {
            throw MacProvisioningFailure.failed(
                "\(endpoint) response did not contain a Response dictionary"
            )
        }
        return response
    }

    private func appleStatusErrorCode(from data: Data) -> Int? {
        guard let root = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let response = root["Response"] as? [String: Any],
              let status = response["Status"] as? [String: Any],
              let raw = status["ec"] else {
            return nil
        }
        if let number = raw as? NSNumber {
            return number.intValue
        }
        if let integer = raw as? Int {
            return integer
        }
        if let string = raw as? String {
            return Int(string)
        }
        return nil
    }

    private func uint64Value(_ raw: Any) -> UInt64? {
        if let number = raw as? NSNumber {
            guard number.int64Value >= 0 else { return nil }
            return number.uint64Value
        }
        if let integer = raw as? UInt64 {
            return integer
        }
        if let integer = raw as? Int, integer >= 0 {
            return UInt64(integer)
        }
        if let string = raw as? String {
            return UInt64(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private func intValue(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber { return number.intValue }
        if let integer = raw as? Int { return integer }
        if let string = raw as? String {
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private func mapProvisioningFailure(_ failure: MacProvisioningFailure) -> Error {
        switch failure {
        case .alreadyProvisioned:
            return AnisetteError.macProvisioningFailed(
                "Apple reports this machine is already provisioned (HTTP 433 / -29002)"
            )
        case .unauthorized(let reason):
            return AnisetteError.macProvisioningFailed(
                "Apple rejected provisioning credentials (\(reason))"
            )
        case .rateLimited(let reason):
            return AnisetteError.macProvisioningFailed(
                "Apple rate-limited provisioning (\(reason)); wait before retrying"
            )
        case .resyncRequired(let reason):
            return AnisetteError.macProvisioningFailed(
                "Apple requested anisette resync during provisioning (\(reason))"
            )
        case .pendingSession(let reason):
            return AnisetteError.macProvisioningFailed(
                "CoreADI still has a pending provisioning session (\(reason))"
            )
        case .failed(let reason):
            return AnisetteError.macProvisioningFailed(reason)
        }
    }

    private func mapResyncFailure(_ failure: MacProvisioningFailure) -> Error {
        switch failure {
        case .alreadyProvisioned:
            return AnisetteError.macResyncFailed(
                "Apple rejected resync because this machine is already provisioned (HTTP 433 / -29002)"
            )
        case .unauthorized(let reason):
            return AnisetteError.macResyncFailed(
                "Apple rejected resync credentials (\(reason))"
            )
        case .rateLimited(let reason):
            return AnisetteError.macResyncFailed(
                "Apple rate-limited resync (\(reason)); wait before retrying"
            )
        case .resyncRequired(let reason):
            return AnisetteError.macResyncFailed(
                "Apple still requires anisette resync after one attempt (\(reason))"
            )
        case .pendingSession(let reason):
            return AnisetteError.macResyncFailed(
                "CoreADI has a pending provisioning session during resync (\(reason))"
            )
        case .failed(let reason):
            return AnisetteError.macResyncFailed(reason)
        }
    }

    private static func isPendingSessionError(_ error: Error) -> Bool {
        guard case AnisetteKit.AnisetteError.adiError(let code, _) = error else {
            return false
        }
        return code == -45063
    }

    // MARK: - Identity and store persistence

    private func loadOrCreateIdentity() throws -> MacODAIdentity {
        if FileManager.default.fileExists(atPath: identityURL.path) {
            return try loadStoredIdentity()
        }

        // Without the identity we cannot know which host UUID owns any leftover virtual store.
        try clearStore()
        let identity = MacODAIdentity.generate()
        try saveIdentity(identity)
        debugLog("[MacODAProvider] Created a new on-device Mac identity")
        return identity
    }

    private func loadStoredIdentity() throws -> MacODAIdentity {
        let data: Data
        do {
            data = try Data(contentsOf: identityURL)
        } catch {
            throw AnisetteError.macIdentityInvalid(
                "Could not read identity.json: \(error.localizedDescription)"
            )
        }

        let identity: MacODAIdentity
        do {
            identity = try JSONDecoder().decode(MacODAIdentity.self, from: data)
        } catch {
            throw AnisetteError.macIdentityInvalid(
                "identity.json is malformed: \(error.localizedDescription)"
            )
        }
        try validate(identity)
        return identity
    }

    private func validate(_ identity: MacODAIdentity) throws {
        let deviceSuffix = identity.deviceID.hasPrefix("00006000-")
            ? String(identity.deviceID.dropFirst(9))
            : ""
        guard deviceSuffix.count == 16, isHex(deviceSuffix) else {
            throw AnisetteError.macIdentityInvalid("device_id has an unexpected shape")
        }
        guard identity.localUserUUID.count == 32, isHex(identity.localUserUUID) else {
            throw AnisetteError.macIdentityInvalid("local_user_uuid is not 32 hex characters")
        }
        guard identity.hostUUID.count == 32, isHex(identity.hostUUID) else {
            throw AnisetteError.macIdentityInvalid("host_uuid is not 32 hex characters")
        }
        guard identity.serial.count == 12, identity.serial.hasPrefix("C02") else {
            throw AnisetteError.macIdentityInvalid("serial has an unexpected shape")
        }
    }

    private func saveIdentity(_ identity: MacODAIdentity) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(identity)
        try MacODAStorage.writeAtomic(data, to: identityURL)
    }

    private func loadStoreFiles() throws -> [(name: String, data: Data)] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: storeDirectory.path) else {
            return []
        }

        let urls = try fileManager.contentsOfDirectory(
            at: storeDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )
        var files: [(name: String, data: Data)] = []
        for url in urls {
            let name = url.lastPathComponent
            guard name != "adi.pb",
                  !name.hasSuffix(".partial"),
                  isSafeStoreFilename(name) else {
                continue
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            files.append((name, try Data(contentsOf: url)))
        }
        return files.sorted { $0.name < $1.name }
    }

    private func saveStoreFiles(_ files: [(name: String, data: Data)]) throws {
        var hasRealFile = false
        for file in files {
            guard file.name != "adi.pb",
                  !file.name.hasSuffix(".partial"),
                  isSafeStoreFilename(file.name) else {
                continue
            }
            try MacODAStorage.writeAtomic(
                file.data,
                to: storeDirectory.appendingPathComponent(file.name)
            )
            if !file.data.isEmpty {
                hasRealFile = true
            }
        }
        guard hasRealFile else {
            throw AnisetteError.macProvisioningFailed(
                "CoreADI produced no persistent provisioning files"
            )
        }
    }

    private func clearStore() throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: storeDirectory.path) {
            try fileManager.removeItem(at: storeDirectory)
        }
        try fileManager.createDirectory(
            at: storeDirectory,
            withIntermediateDirectories: true
        )
    }

    public func resetProvisioningState() throws {
        let fileManager = FileManager.default
        let partialIdentity = URL(fileURLWithPath: identityURL.path + ".partial")
        if fileManager.fileExists(atPath: identityURL.path) {
            try fileManager.removeItem(at: identityURL)
        }
        if fileManager.fileExists(atPath: partialIdentity.path) {
            try fileManager.removeItem(at: partialIdentity)
        }
        try clearStore()
        cachedURLBag = nil
        debugLog("[MacODAProvider] Reset macOS CoreADI identity and store")
    }

    private func isSafeStoreFilename(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
    }

    // MARK: - Utilities

    private func dataFromHex(_ string: String) -> Data? {
        guard string.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        data.reserveCapacity(string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            guard let byte = UInt8(string[index..<next], radix: 16) else {
                return nil
            }
            data.append(byte)
            index = next
        }
        return data
    }

    private func isHex(_ string: String) -> Bool {
        !string.isEmpty && string.allSatisfy { $0.isHexDigit }
    }

    private static func nowMillis() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }

    private static func utcTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }
}
