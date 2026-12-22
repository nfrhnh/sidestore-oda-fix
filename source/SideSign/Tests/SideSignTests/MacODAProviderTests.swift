//
//  MacODAProviderTests.swift
//  SideSignTests
//

import Foundation
import Testing
import AnisetteKit
@testable import SideSign

private func plistData(_ object: Any) throws -> Data {
    try PropertyListSerialization.data(
        fromPropertyList: object,
        format: .xml,
        options: 0
    )
}

private final class FakeTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedRequests: [URLRequest] = []
    private var finishStatuses: [Int]
    private var syncResponse: (status: Int, data: Data)
    private var finishCount = 0
    private var syncCount = 0

    init(
        finishStatuses: [Int] = [200],
        syncResponse: (status: Int, data: Data)? = nil
    ) throws {
        self.finishStatuses = finishStatuses
        self.syncResponse = try syncResponse ?? (
            status: 200,
            data: try plistData([
                "Response": [
                    "Status": ["ec": 0],
                    "X-Apple-I-MD-RINFO": "17106176"
                ]
            ])
        )
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    var finishRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return finishCount
    }

    var syncRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return syncCount
    }

    func setSyncResponse(status: Int, data: Data) {
        lock.lock()
        syncResponse = (status, data)
        lock.unlock()
    }

    func send(_ request: URLRequest) async throws -> MacODAHTTPResponse {
        locked { recordedRequests.append(request) }

        let path = request.url?.path ?? ""
        if path.hasSuffix("/lookup") {
            return MacODAHTTPResponse(
                data: try plistData([
                    "urls": [
                        "midStartProvisioning": "https://example.test/start",
                        "midFinishProvisioning": "https://example.test/finish",
                        "midSyncMachine": "https://example.test/sync"
                    ]
                ]),
                statusCode: 200
            )
        }
        if path.hasSuffix("/start") {
            return MacODAHTTPResponse(
                data: try plistData([
                    "Response": [
                        "spim": Data("spim".utf8).base64EncodedString()
                    ]
                ]),
                statusCode: 200
            )
        }
        if path.hasSuffix("/finish") {
            let status = locked {
                let status = finishStatuses[min(finishCount, finishStatuses.count - 1)]
                finishCount += 1
                return status
            }
            if status == 200 {
                return MacODAHTTPResponse(
                    data: try plistData([
                        "Response": [
                            "ptm": Data("ptm".utf8).base64EncodedString(),
                            "tk": Data("tk".utf8).base64EncodedString(),
                            "X-Apple-I-MD-RINFO": "17106176"
                        ]
                    ]),
                    statusCode: 200
                )
            }
            return MacODAHTTPResponse(
                data: try plistData([
                    "Response": [
                        "Status": ["ec": -29003, "em": "unauthorized"]
                    ]
                ]),
                statusCode: status
            )
        }
        if path.hasSuffix("/sync") {
            let response = locked {
                syncCount += 1
                return syncResponse
            }
            return MacODAHTTPResponse(data: response.data, statusCode: response.status)
        }
        return MacODAHTTPResponse(data: Data(), statusCode: 404)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class FakeCoreADI: @unchecked Sendable {
    private let lock = NSLock()
    private var beginCalls = 0
    private var endCalls = 0
    private var destroyCalls = 0
    private var updateRoutingCalls = 0
    private var syncCalls = 0
    private var closeCalls = 0
    private var hostUUIDs: [Data] = []

    var failFirstBeginWithPendingSession = false
    var failUpdateRouting = false
    var routing: UInt64 = 17106176

    var beginCount: Int { locked { beginCalls } }
    var endCount: Int { locked { endCalls } }
    var destroyCount: Int { locked { destroyCalls } }
    var updateRoutingCount: Int { locked { updateRoutingCalls } }
    var syncCount: Int { locked { syncCalls } }
    var closeCount: Int { locked { closeCalls } }
    var recordedHostUUIDs: [Data] { locked { hostUUIDs } }

    func makeEngine() -> FakeMacODAEngine {
        FakeMacODAEngine(controller: self)
    }

    fileprivate func nextBegin() throws -> MacCoreADIProvisioningStart {
        let call = locked { () -> Int in
            beginCalls += 1
            return beginCalls
        }
        if failFirstBeginWithPendingSession && call == 1 {
            throw AnisetteKit.AnisetteError.adiError(
                code: -45063,
                description: "Pending ADI session (-45063)"
            )
        }
        return MacCoreADIProvisioningStart(
            cpim: Data("cpim-\(call)".utf8),
            session: UInt32(call)
        )
    }

    fileprivate func recordEnd() {
        locked { endCalls += 1 }
    }

    fileprivate func recordDestroy() {
        locked { destroyCalls += 1 }
    }

    fileprivate func recordUpdateRouting() throws {
        locked { updateRoutingCalls += 1 }
        if failUpdateRouting {
            throw AnisetteKit.AnisetteError.macCoreADIError(reason: "routing failed")
        }
    }

    fileprivate func recordSync() {
        locked { syncCalls += 1 }
    }

    fileprivate func recordClose() {
        locked { closeCalls += 1 }
    }

    fileprivate func recordHostUUID(_ uuid: Data) {
        locked { hostUUIDs.append(uuid) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class FakeMacODAEngine: MacODAEngine, @unchecked Sendable {
    private let controller: FakeCoreADI
    private var store: [String: Data] = [:]
    private var pendingSession: UInt32?

    init(controller: FakeCoreADI) {
        self.controller = controller
    }

    func setHostUUID(_ uuid: Data) throws {
        controller.recordHostUUID(uuid)
    }

    func storePut(name: String, data: Data) throws {
        store[name] = data
    }

    func storeFiles() throws -> [(name: String, data: Data)] {
        store
            .map { (name: $0.key, data: $0.value) }
            .sorted { $0.name < $1.name }
    }

    func headers(dsID: Int64) throws -> MacCoreADIHeaders {
        guard store["provisioned"] != nil else {
            throw AnisetteKit.AnisetteError.macCoreADINotProvisioned
        }
        return MacCoreADIHeaders(
            machineID: Data("mid".utf8),
            oneTimePassword: Data("otp".utf8),
            routing: controller.routing
        )
    }

    func provisioningBegin(
        dsID: Int64,
        spim: Data
    ) throws -> MacCoreADIProvisioningStart {
        let started = try controller.nextBegin()
        pendingSession = started.session
        return started
    }

    func provisioningEnd(
        dsID: Int64,
        session: UInt32,
        ptm: Data,
        tk: Data
    ) throws {
        controller.recordEnd()
        pendingSession = nil
        store["provisioned"] = Data("yes".utf8)
    }

    func provisioningDestroy(session: UInt32) throws {
        controller.recordDestroy()
        if pendingSession == session {
            pendingSession = nil
        }
    }

    func sync(dsID: Int64, sim: Data) throws -> MacCoreADISyncResult {
        controller.recordSync()
        return MacCoreADISyncResult(
            machineID: Data("mid".utf8),
            srm: Data("srm".utf8)
        )
    }

    func updateRouting(dsID: Int64, routing: UInt64) throws {
        try controller.recordUpdateRouting()
        controller.routing = routing
    }

    func close() {
        controller.recordClose()
    }
}

private func makeProvider(
    baseDirectory: URL,
    transport: FakeTransport,
    coreADI: FakeCoreADI
) -> MacODAProvider {
    MacODAProvider(
        baseDirectory: baseDirectory,
        transport: { try await transport.send($0) },
        libraryLoader: { _ in Data("fake-coreadi".utf8) },
        engineFactory: { _, _ in coreADI.makeEngine() }
    )
}

@Suite("MacODAProvider lifecycle")
struct MacODAProviderTests {
    @Test
    func provisioningEndSuccessDoesNotDestroySessionWhenRoutingFails() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport()
        let coreADI = FakeCoreADI()
        coreADI.failUpdateRouting = true
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )

        do {
            _ = try await provider.fetchAnisetteData()
            Issue.record("Expected routing failure")
        } catch {
            #expect(error.localizedDescription.contains("SetIDMSRouting"))
        }

        #expect(coreADI.endCount == 1)
        #expect(coreADI.updateRoutingCount == 1)
        #expect(coreADI.destroyCount == 0)
    }

    @Test
    func unauthorizedFinishDestroysPendingSessionAndRetriesOnceWithFreshIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport(finishStatuses: [401, 200])
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )

        let data = try await provider.fetchAnisetteData()

        #expect(transport.finishRequestCount == 2)
        #expect(coreADI.destroyCount == 1)
        #expect(coreADI.endCount == 1)
        #expect(data.clientInfo == AnisetteConstants.defaultClientInfo)
        #expect(data.userAgent == AnisetteConstants.defaultUserAgent)
        #expect(!data.clientInfo.contains("macOS;"))
    }

    @Test
    func secondUnauthorizedStopsWithoutInfiniteRetry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport(finishStatuses: [401, 401])
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )

        do {
            _ = try await provider.fetchAnisetteData()
            Issue.record("Expected second 401 to stop")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 401"))
        }

        #expect(transport.finishRequestCount == 2)
        #expect(coreADI.destroyCount == 2)
    }

    @Test
    func rateLimitStopsImmediatelyAndDestroysPendingSession() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport(finishStatuses: [429])
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )

        do {
            _ = try await provider.fetchAnisetteData()
            Issue.record("Expected 429 to stop")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 429"))
        }

        #expect(transport.finishRequestCount == 1)
        #expect(coreADI.destroyCount == 1)
    }

    @Test
    func pendingSessionErrorReplacesIdentityAndRetriesOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport()
        let coreADI = FakeCoreADI()
        coreADI.failFirstBeginWithPendingSession = true
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )

        _ = try await provider.fetchAnisetteData()

        #expect(coreADI.beginCount == 2)
        #expect(coreADI.destroyCount == 0)
        #expect(coreADI.endCount == 1)
    }

    @Test
    func resync434StopsAfterOneAttempt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport()
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )
        _ = try await provider.fetchAnisetteData()

        transport.setSyncResponse(status: 434, data: Data())
        do {
            _ = try await provider.answerResync(
                simBase64: Data("sim".utf8).base64EncodedString()
            )
            Issue.record("Expected 434 to stop")
        } catch {
            #expect(error.localizedDescription.contains("after one attempt"))
        }

        #expect(transport.syncRequestCount == 1)
        #expect(coreADI.syncCount == 1)
    }

    @Test
    func resyncRejectsMissingStatusAndNonZeroStatus() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport()
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )
        _ = try await provider.fetchAnisetteData()

        let invalidResponses: [(Data, String)] = [
            (try plistData(["Response": [:]]), "did not contain Status"),
            (try plistData(["Response": ["Status": [:]]]), "numeric Status.ec"),
            (
                try plistData(["Response": ["Status": ["ec": -1, "em": "bad"]]]),
                "Apple rejected resync"
            )
        ]

        for (data, expected) in invalidResponses {
            transport.setSyncResponse(status: 200, data: data)
            do {
                _ = try await provider.answerResync(
                    simBase64: Data("sim".utf8).base64EncodedString()
                )
                Issue.record("Expected resync rejection: \(expected)")
            } catch {
                #expect(error.localizedDescription.contains(expected))
            }
        }
    }

    @Test
    func provisioningHeadersUseMacOSXAndAkdUserAgent() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport()
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )
        _ = try await provider.fetchAnisetteData()

        let requests = transport.requests
        #expect(!requests.isEmpty)
        for request in requests {
            #expect(request.value(forHTTPHeaderField: "User-Agent") == AnisetteConstants.defaultUserAgent)
            #expect(request.value(forHTTPHeaderField: "X-MMe-Client-Info") == AnisetteConstants.defaultClientInfo)
            #expect(request.value(forHTTPHeaderField: "X-MMe-Client-Info")?.contains("macOS;") == false)
        }
    }

    @Test
    func resetRemovesIdentityAndStoreButKeepsLibrary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacODATest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = try FakeTransport()
        let coreADI = FakeCoreADI()
        let provider = makeProvider(
            baseDirectory: directory,
            transport: transport,
            coreADI: coreADI
        )
        _ = try await provider.fetchAnisetteData()

        let libraryDirectory = provider.librariesDirectory
        try FileManager.default.createDirectory(
            at: libraryDirectory,
            withIntermediateDirectories: true
        )
        let libraryFile = libraryDirectory.appendingPathComponent(
            MacCoreADIFetcher.libraryFileName
        )
        try Data("library".utf8).write(to: libraryFile)

        try await provider.resetProvisioningState()

        #expect(!FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("macadi/identity.json").path
        ))
        #expect(FileManager.default.fileExists(atPath: libraryFile.path))
    }
}
