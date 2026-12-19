import XCTest
@testable import CuratorCore

final class CoreTests: XCTestCase {
    /// 样本来自临时 FastAPI 实例和合成截图，包含同步前后的两个服务端快照。
    func testServerFixture() throws {
        struct Fixture: Decodable {
            let tasks: [ScanTask]
            let run, completed: Run
            let manifest: Manifest
            let status: BatchStatus
            let results: Results
            let bindings: [String: AlbumBinding]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "scan", withExtension: "json"))
        let sample = try Wire.decode(Fixture.self, from: Data(contentsOf: url))
        let task = try XCTUnwrap(sample.tasks.first)
        let batch = try XCTUnwrap(sample.run.sessions?.first)
        XCTAssertEqual(task.active?.id, sample.run.id)
        XCTAssertEqual(task.batchSize, 500)
        XCTAssertEqual(batch.totalCount, 1)
        let ids = try sample.manifest.checkedIds(for: sample.run.id, count: batch.totalCount)
        XCTAssertEqual(try sample.status.next(mode: task.analysisMode, total: 1), .sync)
        try sample.results.validate(session: batch.sessionId, mode: task.analysisMode, ids: ids)
        XCTAssertNotNil(sample.bindings["🤖截图"])
        XCTAssertEqual(sample.completed.synced, 1)
        XCTAssertEqual(sample.completed.sessions?.first?.status, "SYNCED")
    }

    func testAddressAndKeyIsolation() throws {
        let device = UUID().uuidString
        let first = try Connection.prepare(address: "http://Home.local:8000/", key: "sample",
                                           device: device, saved: nil)
        XCTAssertEqual(first.address, "http://home.local:8000")
        let again = try Connection.prepare(address: first.address, key: "", device: device, saved: first)
        XCTAssertEqual(again.key, first.key)
        XCTAssertThrowsError(try Connection.prepare(address: "http://other.local", key: "", device: device, saved: first))
        for address in ["ftp://host", "http://host/api", "http://user@host", "http://host:0"] {
            XCTAssertThrowsError(try Connection.origin(address))
        }
    }

    func testPartialGroups() {
        let values = Array(0..<10)
        var options = PerformanceSettings()
        XCTAssertEqual(options.groupSize, 8)
        XCTAssertEqual(values.page(at: 8, size: options.groupSize), [8, 9])
        options.quickGroup = 3
        XCTAssertEqual(options.forMode(.quick).groupSize, 3)
        XCTAssertEqual(options.forMode(.hd).groupSize, 1)
        XCTAssertEqual(options.forMode(.live).groupSize, 1)
    }

    func testMissingIdsMayBeNonContiguous() throws {
        let ids = ["a", "b", "c"]
        let valid = Manifest(runId: "r", localIds: ids, missing: ["a", "c"], failedIds: [])
        XCTAssertEqual(try valid.checkedIds(for: "r", count: 3), Set(ids))
        XCTAssertThrowsError(try valid.checkedIds(for: "other", count: 3))
        for missing in [["a", "a"], ["d"]] {
            let wrong = Manifest(runId: "r", localIds: ids, missing: missing, failedIds: [])
            XCTAssertThrowsError(try wrong.checkedIds(for: "r", count: 3))
        }
    }

    func testPollTransitions() throws {
        func status(_ state: String) -> BatchStatus {
            BatchStatus(status: state, stageLabel: "", analysisMode: .quick,
                        totalCount: 2, progress: 0, error: nil)
        }
        for state in ["QUEUED", "RUNNING_L1", "RUNNING_L2"] {
            XCTAssertEqual(try status(state).next(mode: .quick, total: 2), .poll)
        }
        XCTAssertEqual(try status("READY").next(mode: .quick, total: 2), .sync)
        XCTAssertEqual(try status("SYNCED").next(mode: .quick, total: 2), .skip)
        XCTAssertThrowsError(try status("FAILED").next(mode: .quick, total: 2))
        XCTAssertThrowsError(try status("READY").next(mode: .live, total: 2))
    }

    func testValidateBeforeChangingAlbums() throws {
        let summary = Results.Summary(total: 2, keep: 1, toReview: 1)
        let screenshot = Results.Group(albumName: "🤖截图", localIds: ["a"])
        func result(_ id: String) -> Results {
            let review = Results.Group(albumName: "🤖待清理-杂物", localIds: [id])
            return Results(sessionId: "s", analysisMode: .quick, albums: [screenshot, review], summary: summary, failedIds: [])
        }
        try result("b").validate(session: "s", mode: .quick, ids: ["a", "b"])
        for id in ["a", "unknown"] {
            XCTAssertThrowsError(try result(id).validate(session: "s", mode: .quick, ids: ["a", "b"]))
        }
    }

    func testMultipartWithLivePhoto() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let still = directory.appendingPathComponent("still")
        let video = directory.appendingPathComponent("video")
        let body = directory.appendingPathComponent("body")
        try Data("MAIN".utf8).write(to: still)
        try Data("MOV".utf8).write(to: video)
        let meta = Metadata(localId: "abcd", takenAt: 1, modifiedAt: nil, width: 100, height: 100, mediaSubtypes: 8)
        let item = Material(metadata: meta, still: still, video: video)
        let size = try Multipart.write([item], to: body, boundary: "test")
        let bytes = try Data(contentsOf: body)
        let content = String(decoding: bytes, as: UTF8.self)
        XCTAssertEqual(size, bytes.count)
        XCTAssertTrue(content.contains("\"local_id\":\"abcd\""))
        XCTAssertTrue(content.contains("\"media_subtypes\":8"))
        XCTAssertFalse(content.contains("modified_at"))
        XCTAssertTrue(content.contains("name=\"files\"; filename=\"0.img\""))
        XCTAssertTrue(content.contains("name=\"video\"; filename=\"0.mov\""))
        XCTAssertTrue(content.hasSuffix("MOV\r\n--test--\r\n"))
    }
}
