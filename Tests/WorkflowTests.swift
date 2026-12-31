import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import CuratorCore

/// 为每个用例分配唯一主机，只有注入本次 URLSession 的请求才会被拦截。
private final class WorkflowProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var servers: [String: WorkflowFixture] = [:]

    static func register(_ fixture: WorkflowFixture?, at host: String) {
        lock.lock()
        defer { lock.unlock() }
        servers[host] = fixture
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.lock()
        let fixture = Self.servers[request.url?.host ?? ""]
        Self.lock.unlock()
        guard let fixture, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Task {
            do {
                let (code, data) = try await fixture.respond(to: request)
                var headers = ["Content-Type": "application/json"]
                if code == 422 && fixture.scenario == .rejectedPhoto { headers["X-Photo-Error"] = "invalid-media" }
                guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                                     headerFields: headers) else {
                    throw URLError(.badServerResponse)
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
}

/// 模拟已经上传过一张的执行。后续每页一张，第一批未同步时允许继续上传第二批。
private actor WorkflowFixture: PhotoSource {
    enum Scenario {
        case continuous, rejectedPhoto, invalidMetadata, albumError, offlinePhoto, resume, changed, emptyIncrement
        case unavailableInfo, unavailableTasks, emptyTasks
    }
    let scenario: Scenario
    private(set) var events: [String] = []
    private(set) var prepared: [String] = []
    private var uploaded = 1
    private(set) var offsets: [Int] = []
    private var received = 0
    private var generation = "version"
    private var failed = 0

    init(_ scenario: Scenario) { self.scenario = scenario }

    private func snapshot() -> [String: Any] {
        let ready = uploaded + failed > 1
        let first: [String: Any] = [
            "batch_id": "one", "number": 1, "status": ready ? "READY" : "UPLOADING",
            "total_count": 2, "uploaded_count": ready ? 2 - failed : 1, "failed_count": failed
        ]
        return [
            "task_id": "task", "run_id": "run", "kind": "full", "generation": generation,
            "upload_status": uploaded + failed == 3 ? "COMPLETED" : "UPLOADING",
            "analysis_status": ready ? "RUNNING" : "PENDING", "sync_status": "PENDING",
            "state": "ACTIVE", "status": ready ? "READY" : "UPLOADING",
            "created_at": 1, "analysis_mode": "quick", "expected": 3, "received": 3,
            "skipped": 0, "uploaded": uploaded, "failed": failed, "analyzed": ready ? 2 - failed : 0,
            "synced": 0, "batch_count": 2, "current_batch": first
        ]
    }

    func plan() async throws -> ScanPlan {
        if scenario == .emptyIncrement {
            let task = ScanTask(taskId: "task", requestId: nil, name: "增量", scope: .all,
                                analysisMode: .quick, batchSize: 2, latest: nil)
            return ScanPlan(spec: task.spec, existing: task, kind: .incremental, selected: [])
        }
        var data = snapshot()
        if [.resume, .changed].contains(scenario) {
            let local = try await ManifestSnapshot.capture(count: 3, photos: self) { _ in }
            data["state"] = "MANIFEST"
            received = 2
            data["received"] = received
            data["uploaded"] = 0
            data["upload_status"] = "PENDING"
            data["snapshot_id"] = scenario == .changed ? String(repeating: "0", count: 64) : local.id
        }
        let run = try Wire.decode(Run.self, from: JSONSerialization.data(withJSONObject: data))
        let task = ScanTask(taskId: "task", requestId: nil, name: "恢复", scope: .all, analysisMode: .quick,
                            batchSize: 2, latest: run)
        return ScanPlan(spec: task.spec, existing: task, kind: .full, selected: [])
    }

    // Foundation 在部分系统上将 JSON 请求体转成流后再交给 URLProtocol。
    private func fields(of request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&bytes, maxLength: 4096)
                if count < 0 { throw Problem("无法读取模拟请求体") }
                if count == 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func respond(to request: URLRequest) throws -> (Int, Data) {
        func json(_ value: [String: Any], _ code: Int = 200) throws -> (Int, Data) {
            (code, try JSONSerialization.data(withJSONObject: value))
        }
        let path = request.url?.path ?? ""
        events.append(path)
        switch path {
        case "/api/v1/system/info":
            if scenario == .unavailableInfo { return try json(["detail": "offline"], 503) }
            return try json(["protocol_version": 4, "max_upload_files": 20, "max_pending_size": 100])
        case "/api/v1/tasks" where scenario == .unavailableTasks:
            return try json(["detail": "busy"], 503)
        case "/api/v1/tasks" where scenario == .emptyTasks:
            return (200, Data("[]".utf8))
        case "/api/v1/tasks/task/runs":
            let body = try fields(of: request)
            XCTAssertEqual(body["expected"] as? Int, 0)
            XCTAssertEqual(body["kind"] as? String, "incremental")
            generation = try XCTUnwrap(body["generation"] as? String)
            return try json(["run_id": "run"])
        case "/api/v1/runs/run":
            var run = snapshot()
            if scenario == .emptyIncrement {
                for key in ["expected", "received", "uploaded", "batch_count"] { run[key] = 0 }
                for key in ["state", "status", "upload_status", "analysis_status", "sync_status"] {
                    run[key] = "COMPLETED"
                }
                run["kind"] = "incremental"
                run["current_batch"] = nil
            }
            return try json(run)
        case "/api/v1/runs/run/restart-manifest":
            let fields = try self.fields(of: request)
            XCTAssertEqual(fields["previous_received"] as? Int, received)
            generation = try XCTUnwrap(fields["generation"] as? String)
            received = 0
            return try json(["run_id": "run"])
        case "/api/v1/runs/run/manifest":
            let fields = try self.fields(of: request)
            let offset = try XCTUnwrap(fields["offset"] as? Int)
            XCTAssertEqual(offset, received)
            XCTAssertEqual(fields["generation"] as? String, generation)
            let items = try XCTUnwrap(fields["items"] as? [[String: Any]])
            offsets.append(offset)
            received += items.count
            return try json(["received": received, "sealed": received == 3])
        case "/api/v1/runs/run/pending":
            let done = uploaded + failed
            let missing: [String] = done == 3 ? [] : [done == 1 ? "a" : "b"]
            var page = snapshot()
            page["missing"] = missing
            page["total"] = 3
            page["retry_after"] = 0
            return try json(page)
        case "/api/v1/runs/run/photos":
            if uploaded + failed == 1 && (scenario == .rejectedPhoto || scenario == .invalidMetadata) {
                return try json(["detail": "invalid"], 422)
            }
            uploaded += 1
            return try json(["uploaded_count": uploaded])
        case "/api/v1/runs/run/failures":
            failed += 1
            return try json(["run_id": "run", "failed_count": failed])
        case "/api/v1/batches/one/results":
            let album: [String: Any] = ["album_name": "🤖截图", "local_ids": ["seen","a"]]
            return try json(["batch_id": "one", "run_id": "run", "local_ids": ["seen","a"], "analysis_mode": "quick", "failed_ids": [String](),
                             "albums": [album], "summary": ["keep": 2, "total": 2, "to_review": 0]])
        case "/api/v1/tasks/task/albums":
            return try json(["🤖截图": ["title": "截图", "album_id": "album"]])
        case "/api/v1/batches/one/ack": return try json(["batch_id": "one"])
        default: throw Problem("意外请求 " + path)
        }
    }

    func authorize() {}
    func select(_ scope: Scope, ids: [String], incremental: Bool) throws -> Int {
        if scenario == .emptyIncrement { return 0 }
        if [.resume, .changed].contains(scenario) { return 3 }
        throw Problem("不应重新选图")
    }
    func metadata(at offset: Int, count: Int) throws -> [Metadata] {
        let ids = ["seen", "a", "b"]
        return ids.page(at: offset, size: count).map {
            Metadata(localId: $0, takenAt: 1, modifiedAt: nil, width: 100, height: 100, mediaSubtypes: 4)
        }
    }
    func releaseSelection() {}
    func preheat(_ ids: [String], mode: Mode) {}
    func prepare(_ ids: [String], mode: Mode, folder: URL) throws -> [Material] {
        prepared += ids
        if scenario == .offlinePhoto && ids.contains("a") {
            throw PhotoInputError(localId: "a", reason: "无法读取")
        }
        return ids.map { id in
            let meta = Metadata(localId: id, takenAt: 1, modifiedAt: nil, width: 100, height: 100, mediaSubtypes: 4)
            return Material(metadata: meta, jpeg: Data([0, 1, 2]))
        }
    }
    func resolve(_ binding: AlbumBinding) -> String { "album" }
    func add(_ ids: [String], to album: String) throws {
        XCTAssertEqual(ids, ["seen", "a"])
        events.append("album/add")
        if scenario == .albumError { throw Problem("相簿回读失败") }
    }
}

final class WorkflowTests: XCTestCase {
    private func execute(_ fixture: WorkflowFixture, sync: Bool = false) async throws -> Run {
        let host = UUID().uuidString.lowercased() + ".invalid"
        WorkflowProtocol.register(fixture, at: host)
        defer { WorkflowProtocol.register(nil, at: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WorkflowProtocol.self]
        let connection = Connection(address: "https://" + host, key: "example", device: "example")
        var settings = PerformanceSettings()
        settings.maxRetries = 0
        let api = Client(connection, settings: settings, configuration: configuration)
        let flow = Workflow(api: api, photos: fixture, settings: settings) { _ in }
        let plan = try await fixture.plan()
        let run = try await flow.execute(plan)
        if sync { try await AlbumSync(api: api, photos: fixture).apply(run) }
        return run
    }

    func testConnectionProbeChecksEachEndpointOnceWithoutUploadRetries() async throws {
        for scenario in [WorkflowFixture.Scenario.unavailableInfo, .unavailableTasks, .emptyTasks] {
            let fixture = WorkflowFixture(scenario)
            let host = UUID().uuidString.lowercased() + ".invalid"
            WorkflowProtocol.register(fixture, at: host)
            defer { WorkflowProtocol.register(nil, at: host) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [WorkflowProtocol.self]
            let connection = Connection(address: "https://" + host, key: "example", device: "example")
            var settings = PerformanceSettings()
            settings.maxRetries = 1
            do {
                let list = try await Client.probe(connection, settings: settings, configuration: config)
                XCTAssertEqual(scenario, .emptyTasks)
                XCTAssertTrue(list.isEmpty)
            } catch let failure as HTTPFailure {
                XCTAssertNotEqual(scenario, .emptyTasks)
                XCTAssertEqual(failure.status, 503)
            }
            let paths = await fixture.events
            let info = "/api/v1/system/info"
            XCTAssertEqual(paths, scenario == .unavailableInfo ? [info] : [info, "/api/v1/tasks"])
            XCTAssertEqual(config.timeoutIntervalForRequest, 6)
            XCTAssertEqual(config.timeoutIntervalForResource, 6)
            XCTAssertFalse(config.allowsCellularAccess)
        }
    }

    func testCancelledProbeDoesNotContactServer() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let fixture = WorkflowFixture(.emptyTasks)
        WorkflowProtocol.register(fixture, at: host)
        defer { WorkflowProtocol.register(nil, at: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WorkflowProtocol.self]
        let connection = Connection(address: "https://" + host, key: "example", device: "example")
        let check = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Client.probe(connection, settings: PerformanceSettings(), configuration: config)
        }
        do {
            _ = try await check.value
            XCTFail("取消后不能继续验证连接")
        } catch is CancellationError {}
        let paths = await fixture.events
        XCTAssertTrue(paths.isEmpty)
    }

    func testResumeUsesReceivedAndRestartsOnlyChangedDraft() async throws {
        for scenario in [WorkflowFixture.Scenario.resume, .changed] {
            let fixture = WorkflowFixture(scenario)
            _ = try await execute(fixture)
            let events = await fixture.events
            let offsets = await fixture.offsets
            XCTAssertEqual(offsets, [scenario == .resume ? 2 : 0])
            XCTAssertEqual(events.contains("/api/v1/runs/run/restart-manifest"), scenario == .changed)
            XCTAssertFalse(events.contains { $0.hasSuffix("/seal") })
            XCTAssertFalse(events.contains { $0.hasSuffix("/stream") })
        }
    }

    func testEmptyIncrementNeedsNoManifestOrUpload() async throws {
        let fixture = WorkflowFixture(.emptyIncrement)
        let run = try await execute(fixture)
        XCTAssertTrue(run.uploadFinished)
        let events = await fixture.events
        XCTAssertEqual(events, ["/api/v1/system/info", "/api/v1/tasks/task/runs", "/api/v1/runs/run"])
    }

    func testPausedPageIsNotCompletion() async throws {
        let fixture = WorkflowFixture(.continuous)
        let plan = try await fixture.plan()
        let run = try XCTUnwrap(plan.existing?.active)
        let page = PendingPage(runId: run.id, total: 3, uploaded: 1, failed: 0, retryAfter: 5,
                               pause: "容量不足", missing: [], uploadStatus: .uploading,
                               analysisStatus: .pending, syncStatus: .pending, analyzed: 0, synced: 0)
        XCTAssertFalse(try page.finished(for: run, limit: 100))
    }

    func testUploadReturnsWithoutCommitOrAck() async throws {
        let fixture = WorkflowFixture(.continuous)
        let run = try await execute(fixture)
        XCTAssertTrue(run.uploadFinished)
        XCTAssertEqual(run.synced, 0)
        let prepared = await fixture.prepared
        XCTAssertEqual(prepared, ["a", "b"])
        let events = await fixture.events
        XCTAssertFalse(events.contains { $0.contains("/batches/") })
    }

    func testIsolatesOnlyMaterialErrors() async throws {
        for scenario in [WorkflowFixture.Scenario.rejectedPhoto, .offlinePhoto] {
            let run = try await execute(WorkflowFixture(scenario))
            XCTAssertEqual(run.failed, 1)
            XCTAssertEqual(run.uploaded, 2)
        }
        do {
            _ = try await execute(WorkflowFixture(.invalidMetadata))
            XCTFail("协议错误不应隔离")
        } catch let error as HTTPFailure { XCTAssertFalse(error.isPhotoError) }
    }

    func testAckAfterReadback() async throws {
        let fixture = WorkflowFixture(.continuous)
        _ = try await execute(fixture, sync: true)
        let events = await fixture.events
        XCTAssertEqual(Array(events.suffix(2)), ["album/add", "/api/v1/batches/one/ack"])
    }

    func testNoAckOnAlbumFailure() async throws {
        let fixture = WorkflowFixture(.albumError)
        do {
            _ = try await execute(fixture, sync: true)
            XCTFail("回读失败不能确认同步")
        } catch {
            let events = await fixture.events
            XCTAssertEqual(events.last, "album/add")
        }
    }
}
