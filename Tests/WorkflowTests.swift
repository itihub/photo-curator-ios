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

/// 模拟已封存的执行。手机与服务器共用事件序列，验证跨 HTTP 和相簿的先后关系。
private actor WorkflowFixture: PhotoSource {
    enum Scenario { case preload, preloadError, rollingWindow, rejectedPhoto, invalidMetadata, albumError }
    let scenario: Scenario
    private(set) var events: [String] = []
    private(set) var prepared: [[String]] = []
    private(set) var peak = 0
    private var active = 0
    private var polls = 0

    init(_ scenario: Scenario) { self.scenario = scenario }

    private var ids: [String] {
        switch scenario {
        case .preload: return ["seen", "a", "bad", "b", "c"]
        case .preloadError, .rollingWindow: return ["seen"]
        case .rejectedPhoto, .invalidMetadata: return ["a", "bad"]
        case .albumError: return ["a"]
        }
    }

    // 用事件决定首批何时就绪，避免依赖网络或线程调度的偶然先后次序。
    private var beforeReady: String? {
        switch scenario {
        case .preload: return "two/photos"
        case .preloadError: return "two/readError"
        case .rollingWindow: return "three/preparing"
        default: return nil
        }
    }

    private func snapshot() -> [String: Any] {
        let extra = scenario == .rollingWindow ? ["two", "three"] : (beforeReady == nil ? [] : ["two"])
        let done = events.contains((extra.last ?? "one") + "/ack")
        let ready = scenario == .albumError
        let count = ids.count + extra.count
        let failed = done && ids.contains("bad") ? 1 : 0
        let initial = scenario == .rejectedPhoto || scenario == .invalidMetadata ? 0 : 1
        let state = done ? "SYNCED" : (ready ? "READY" : "UPLOADING")
        var batches: [[String: Any]] = [[
            "session_id": "one", "status": state, "total_count": ids.count,
            "uploaded_count": done ? ids.count - failed : initial, "failed_count": failed
        ]]
        for sid in extra {
            batches.append(["session_id": sid, "status": state, "total_count": 1,
                            "uploaded_count": done ? 1 : 0, "failed_count": 0])
        }
        return [
            "task_id": "task", "run_id": "run", "kind": "full", "generation": "version",
            "state": done ? "COMPLETED" : "ACTIVE", "status": done ? "COMPLETED" : state,
            "created_at": 1, "analysis_mode": "quick", "expected": count, "received": count,
            "skipped": 0, "uploaded": done ? count - failed : initial, "failed": failed,
            "analyzed": done ? count - failed : (ready ? 1 : 0), "synced": done ? count - failed : 0,
            "prefetch_batches": extra.count,
            "batch_count": batches.count, "sessions": batches
        ]
    }

    func plan() throws -> ScanPlan {
        let run = try Wire.decode(Run.self, from: JSONSerialization.data(withJSONObject: snapshot()))
        let task = ScanTask(taskId: "task", requestId: nil, name: "恢复", scope: .all, analysisMode: .quick,
                            batchSize: 5, latest: run)
        return ScanPlan(spec: task.spec, existing: task, kind: .full, selected: [])
    }

    func respond(to request: URLRequest) throws -> (Int, Data) {
        func json(_ body: [String: Any], code: Int = 200) throws -> (Int, Data) {
            (code, try JSONSerialization.data(withJSONObject: body))
        }
        let path = request.url?.path ?? ""
        if path == "/api/v1/runs/run" { return try json(snapshot()) }
        if path == "/api/v1/tasks/task/albums" {
            return try json(["🤖截图": ["title": "截图", "album_id": "album"]])
        }
        let parts = path.split(separator: "/")
        guard parts.count == 5, parts[2] == "sessions" else { throw Problem("意外请求 " + path) }
        let sid = String(parts[3])
        let action = String(parts[4])
        let event = sid + "/" + action
        events.append(event)
        let uploads = events.filter { $0 == sid + "/photos" }.count
        let all = sid == "one" ? ids : [sid == "two" ? "next" : "last"]
        let failed = events.contains(sid + "/failures") ? ["bad"] : []
        let good = all.filter { !failed.contains($0) }
        let firstUploads = ids.contains("bad") ? (scenario == .preload ? 2 : 3) : 0
        let expectedUploads = sid == "one" ? firstUploads : 1
        let complete = uploads == expectedUploads && (!all.contains("bad") || !failed.isEmpty)
        switch action {
        case "manifest":
            let missing = complete ? [] : good.filter { $0 != "seen" }
            return try json(["run_id": "run", "local_ids": all, "missing": missing, "failed_ids": failed])
        case "photos":
            if scenario == .invalidMetadata { return try json(["detail": "Invalid metadata array"], code: 422) }
            // Linux 的 URLProtocol 不保证能读取 upload(fromFile:) 的请求体。
            // 按串行请求顺序模拟整组拒收、左半成功、右半拒收。
            if scenario == .rejectedPhoto && uploads != 2 {
                return try json(["detail": "无法解码图片"], code: 422)
            }
            return try json(["uploaded_count": uploads])
        case "failures":
            if let data = request.httpBody {
                let body = try Wire.decode([String: [FailureItem]].self, from: data)
                XCTAssertEqual(body["items"]?.map(\.localId), ["bad"])
            }
            return try json(["session_id": sid, "failed_count": 1])
        case "commit", "ack":
            XCTAssertTrue(complete, "清单仍有缺失照片")
            return try json(["session_id": sid])
        case "status":
            let pending = sid == "one" && (beforeReady.map { !events.contains($0) } ?? false)
            polls += 1
            guard polls < 24 else { throw Problem("等待预上传超时") }
            return try json(["status": pending ? "RUNNING_L1" : "READY", "stage_label": "分析",
                             "analysis_mode": "quick", "total_count": all.count, "progress": pending ? 30 : 100])
        case "results":
            let albums: [[String: Any]] = sid == "one" ? [["album_name": "🤖截图", "local_ids": good]] : []
            return try json(["session_id": sid, "analysis_mode": "quick", "failed_ids": failed,
                             "albums": albums, "summary": ["keep": good.count, "total": good.count, "to_review": 0]])
        default:
            throw Problem("意外操作 " + event)
        }
    }

    func authorize() {}
    func select(_ scope: Scope, ids: [String], incremental: Bool) throws -> Int {
        throw Problem("恢复已封存的任务不应重新选图")
    }
    func metadata(at offset: Int, count: Int) throws -> [Metadata] { throw Problem("不应重传清单") }
    func releaseSelection() {}
    func preheat(_ ids: [String], mode: Mode) {}

    func prepare(_ ids: [String], mode: Mode, folder: URL) async throws -> [Material] {
        prepared.append(ids)
        active += 1
        defer { active -= 1 }
        peak = max(peak, active)
        if scenario == .preloadError && ids == ["next"] {
            events.append("two/readError")
            throw PhotoInputError(localId: "next", reason: "第二批原件不可用")
        }
        if scenario == .rollingWindow && ids == ["last"] {
            events.append("three/preparing")
            // 若第二批必须等第三批准备完成才能提交，则在此处快速失败。
            for _ in 0..<200 where !events.contains("two/commit") { try await Task.sleep(for: .milliseconds(5)) }
            guard events.contains("two/commit") else { throw Problem("等待第二批提交超时") }
        }
        if scenario == .preload {
            // 第一组让出 actor，等第二组开始。使用有界等待，串行退化会导致断言失败。
            for _ in 0..<100 where peak < 2 { try await Task.sleep(for: .milliseconds(5)) }
            if ids.contains("bad") { throw PhotoInputError(localId: "bad", reason: "iCloud 原件不可用") }
        }
        return ids.map { id in
            let meta = Metadata(localId: id, takenAt: 1, modifiedAt: nil, width: 100, height: 100, mediaSubtypes: 4)
            return Material(metadata: meta, jpeg: Data([0, 1, 2]))
        }
    }

    func resolve(_ binding: AlbumBinding) -> String { "album" }
    func add(_ ids: [String], to album: String) throws {
        XCTAssertEqual(album, "album")
        XCTAssertEqual(ids, self.ids.filter { $0 != "bad" })
        events.append("album/add")
        if scenario == .albumError { throw Problem("相簿回读失败") }
    }
}

final class WorkflowTests: XCTestCase {
    private func execute(_ fixture: WorkflowFixture) async throws -> Run {
        let host = UUID().uuidString.lowercased() + ".invalid"
        WorkflowProtocol.register(fixture, at: host)
        defer { WorkflowProtocol.register(nil, at: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WorkflowProtocol.self]
        let connection = Connection(address: "https://" + host, key: "example", device: "example")
        var settings = PerformanceSettings()
        settings.quickGroup = 2
        settings.quickUploads = 2
        settings.pollSeconds = 0.01
        settings.maxRetries = 0
        settings.isolateFailures = fixture.scenario != .preloadError
        let client = Client(connection, settings: settings, configuration: configuration)
        let flow = Workflow(api: client, photos: fixture, settings: settings) { _ in }
        let plan = try await fixture.plan()
        return try await flow.execute(plan)
    }

    func testMissingOnlyWithConcurrentGroupsAndPreload() async throws {
        let fixture = WorkflowFixture(.preload)
        let result = try await execute(fixture)
        XCTAssertEqual(result.synced, 5)
        XCTAssertEqual(result.failed, 1)
        let peak = await fixture.peak
        let prepared = await fixture.prepared
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(prepared.flatMap { $0 }.sorted(), ["a", "a", "b", "bad", "c", "next"])
        let events = await fixture.events
        let ordered = ["one/failures", "one/commit", "two/photos", "one/results",
                       "album/add", "one/ack", "two/commit", "two/results", "two/ack"]
        XCTAssertEqual(events.filter { ordered.contains($0) }, ordered)
        XCTAssertEqual(events.filter { $0 == "one/photos" }.count, 2)
    }

    func testPreloadErrorPropagatesOnlyAfterFirstBatchAck() async throws {
        let fixture = WorkflowFixture(.preloadError)
        do {
            _ = try await execute(fixture)
            XCTFail("关闭隔离时应返回第二批的读取错误")
        } catch let issue as PhotoInputError {
            XCTAssertEqual(issue.localId, "next")
        }
        let events = await fixture.events
        XCTAssertEqual(events.filter { $0 != "one/status" }, [
            "one/manifest", "one/commit", "two/manifest", "two/readError", "one/results", "album/add", "one/ack"
        ])
    }

    func testSecondBatchCommitsWhileThirdIsStillPreparing() async throws {
        let fixture = WorkflowFixture(.rollingWindow)
        let result = try await execute(fixture)
        XCTAssertEqual(result.synced, 3)
        let events = await fixture.events
        let ordered = ["one/commit", "two/photos", "three/preparing", "one/ack", "two/commit",
                       "two/ack", "three/commit", "three/ack"]
        XCTAssertEqual(events.filter { ordered.contains($0) }, ordered)
    }

    func testInvalidMultipartIsSplitBeforeIsolatingOnePhoto() async throws {
        let fixture = WorkflowFixture(.rejectedPhoto)
        let result = try await execute(fixture)
        let groups = await fixture.prepared
        XCTAssertEqual(groups, [["a", "bad"], ["a"], ["bad"]])
        let events = await fixture.events
        XCTAssertEqual(events.filter { !$0.hasSuffix("manifest") }, [
            "one/photos", "one/photos", "one/photos", "one/failures", "one/commit",
            "one/status", "one/results", "album/add", "one/ack"
        ])
        XCTAssertEqual(result.synced, 1)
        XCTAssertEqual(result.failed, 1)
    }

    func testInvalidMetadataStopsWithoutIsolatingPhotos() async throws {
        let fixture = WorkflowFixture(.invalidMetadata)
        do {
            _ = try await execute(fixture)
            XCTFail("协议错误必须保留断点")
        } catch let failure as HTTPFailure {
            XCTAssertEqual(failure.status, 422)
            XCTAssertFalse(failure.isPhotoError)
        }
        let events = await fixture.events
        XCTAssertEqual(events, ["one/manifest", "one/photos"])
    }

    func testReadyBatchNeverAcknowledgedWhenAlbumReadbackFails() async throws {
        let fixture = WorkflowFixture(.albumError)
        do {
            _ = try await execute(fixture)
            XCTFail("相簿未确认，批次不能完成")
        } catch {
            XCTAssertEqual(error.localizedDescription, "相簿回读失败")
        }
        let events = await fixture.events
        XCTAssertEqual(events, ["one/manifest", "one/status", "one/results", "album/add"])
    }
}
