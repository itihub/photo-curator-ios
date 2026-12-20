import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CuratorCore

/// 模拟服务端 ACK 已落库，但 HTTP 回执在返回前丢失，验证客户端按状态恢复。
private final class LostReceiptServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, request.value(forHTTPHeaderField: "X-API-Key") == "sample",
              request.value(forHTTPHeaderField: "X-Device-ID") == "phone" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if request.httpMethod == "POST", url.path == "/api/v1/batches/s/ack" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        guard request.httpMethod == "GET", url.path == "/api/v1/batches/s/status",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let payload = #"{"status":"SYNCED","stage_label":"ok","analysis_mode":"quick","total_count":1,"progress":100}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class TransportTests: XCTestCase {
    func testLostAckResolvesFromStatusWithoutAnotherPost() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LostReceiptServer.self]
        var settings = PerformanceSettings()
        settings.maxRetries = 0
        settings.wifiOnly = false
        let api = Client(Connection(address: "https://example.invalid", key: "sample", device: "phone"),
                         settings: settings, configuration: config)
        try await api.acknowledge("s", action: "ack")
    }

    func testDoNotBlindlyReplayCreationOrDraftReplacement() throws {
        let bare = try Wire.encode(["name": "任务"])
        let token = String(repeating: "a", count: 32)
        let generation = try Wire.encode(["generation": token])
        let creation = try Wire.encode(["request_id": token])
        XCTAssertFalse(RetryPolicy.canReplay(path: "tasks", body: bare))
        XCTAssertFalse(RetryPolicy.canReplay(path: "tasks/t/runs", body: bare))
        XCTAssertFalse(RetryPolicy.canReplay(path: "runs/r/restart-manifest", body: generation))
        XCTAssertFalse(RetryPolicy.canReplay(path: "runs/r/photos", body: bare))
        XCTAssertTrue(RetryPolicy.canReplay(path: "tasks", body: creation))
        for path in ["tasks/t/runs", "runs/r/manifest", "runs/r/retry", "runs/r/failures"] {
            XCTAssertTrue(RetryPolicy.canReplay(path: path, body: generation))
        }
    }

    func testTransientErrorsAndBoundedBackoff() {
        XCTAssertTrue(RetryPolicy.transient(URLError(.networkConnectionLost)))
        XCTAssertFalse(RetryPolicy.transient(URLError(.cancelled)))
        XCTAssertFalse(RetryPolicy.transient(URLError(.serverCertificateUntrusted)))
        XCTAssertFalse(RetryPolicy.transient(CancellationError()))
        for code in [408, 429, 500, 502, 503, 504] {
            XCTAssertTrue(RetryPolicy.transient(HTTPFailure(status: code, detail: "")))
        }
        for code in [401, 403, 409, 413, 422] {
            XCTAssertFalse(RetryPolicy.transient(HTTPFailure(status: code, detail: "")))
        }
        XCTAssertEqual((1...6).map(RetryPolicy.delay), [2, 4, 8, 16, 30, 30])
    }

    func testMissingReceiptDuringConcurrentUpload() throws {
        let all = ["a", "b", "c", "d"]
        let done = try RetryPolicy.reconcile(ids: ["b", "c"], all: all, missing: ["a"], failed: ["d"])
        XCTAssertTrue(done.remaining.isEmpty)
        XCTAssertEqual(done.received, 2)
        let partial = try RetryPolicy.reconcile(ids: ["b", "c"], all: all, missing: ["a", "c"], failed: ["d"])
        XCTAssertEqual(partial.remaining, Set(["c"]))
        XCTAssertEqual(partial.received, 1)
        XCTAssertThrowsError(try RetryPolicy.reconcile(ids: ["x"], all: all, missing: [], failed: []))
        let isolated = try RetryPolicy.reconcile(ids: ["a"], all: ["a"], missing: [], failed: ["a"])
        XCTAssertTrue(isolated.remaining.isEmpty)
        XCTAssertEqual(isolated.received, 0)
        let mixed = try RetryPolicy.reconcile(ids: ["a", "b"], all: all, missing: ["b"], failed: ["a"])
        XCTAssertEqual(mixed.remaining, Set(["b"]))
        XCTAssertThrowsError(try RetryPolicy.reconcile(ids: ["b"], all: all, missing: ["a"], failed: ["a"]))
    }

    func testSmallJpegNeedsOnlyOneFileAndCanRebuildBodyForSubset() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let body = folder.appendingPathComponent("body")
        let items = ["A", "B"].map { id in
            Material(metadata: Metadata(localId: id, takenAt: 0, modifiedAt: nil, width: 20,
                                        height: 20, mediaSubtypes: 0),
                     jpeg: Data("JPEG-\(id)".utf8))
        }
        let both = try Multipart.write(items, to: body, boundary: "test")
        let subset = try Multipart.write([items[1]], to: body, boundary: "test")
        let bytes = try Data(contentsOf: body)
        XCTAssertEqual(items[0].byteCount, 6)
        XCTAssertGreaterThan(both, subset)
        XCTAssertEqual(bytes.count, subset)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("JPEG-A"))
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).hasSuffix("JPEG-B\r\n--test--\r\n"))
    }
}
