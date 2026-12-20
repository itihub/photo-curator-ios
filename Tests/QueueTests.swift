import XCTest
@testable import CuratorCore

final class QueueTests: XCTestCase {
    private func task(_ item: QueuedScan, run: String, state: String, generation: String) throws -> ScanTask {
        let json = """
        {"task_id":"t","request_id":"\(item.id)","scope":"all","analysis_mode":"quick","batch_size":100,
         "name":"Test","latest":{"run_id":"\(run)","task_id":"t","state":"\(state)","kind":"full",
         "status":"\(state)","generation":"\(generation)","created_at":1,"analysis_mode":"quick",
         "expected":1,"received":1,"failed":0,"skipped":0,"uploaded":0,"analyzed":0,"synced":0,
         "upload_status":"PENDING","analysis_status":"PENDING","sync_status":"PENDING",
         "batch_count":1}}
        """
        return try Wire.decode(ScanTask.self, from: Data(json.utf8))
    }

    func testRecoverCreatedTaskAndLostCompletionReceipt() throws {
        var spec = TaskSpec()
        spec.scope = .all
        let entry = QueuedScan(ScanPlan(spec: spec, existing: nil, kind: .full, selected: []))
        let saved = try JSONEncoder().encode(entry)
        var restored = try JSONDecoder().decode(QueuedScan.self, from: saved)
        XCTAssertEqual(try restored.plan(using: [])?.spec.requestId, entry.id)
        let draft = try task(entry, run: "r", state: "MANIFEST", generation: entry.id)
        let plan = try XCTUnwrap(restored.plan(using: [draft]))
        XCTAssertEqual(plan.generation, entry.id)
        restored.rememberDraft(try XCTUnwrap(draft.active))
        let resumed = try task(entry, run: "r", state: "ACTIVE", generation: "rebuilt")
        XCTAssertEqual(try restored.plan(using: [resumed])?.existing?.active?.id, "r")
        let done = try task(entry, run: "r", state: "COMPLETED", generation: "rebuilt")
        XCTAssertNil(try restored.plan(using: [done]))
        let other = try task(entry, run: "another", state: "ACTIVE", generation: "different")
        XCTAssertThrowsError(try restored.plan(using: [other]))
    }

    func testFailuresAreDisjointFromUploadedAndMissing() throws {
        let wrong = Manifest(runId: "r", localIds: ["a"], missing: ["a"], failedIds: ["a"])
        XCTAssertThrowsError(try wrong.checkedIds(for: "r", count: 1))
        let group = Results.Group(albumName: "🤖截图", localIds: ["a"])
        let summary = Results.Summary(total: 0, keep: 0, toReview: 0)
        let bad = Results(batchId: "s", runId: "r", localIds: ["a"], analysisMode: .hd, albums: [group], summary: summary, failedIds: ["a"])
        XCTAssertThrowsError(try bad.validate(batch: "s", run: "r", mode: .hd, count: 1, failed: 1))
        let none = Results(batchId: "s", runId: "r", localIds: ["a"], analysisMode: .hd, albums: [], summary: summary, failedIds: ["a"])
        try none.validate(batch: "s", run: "r", mode: .hd, count: 1, failed: 1)
    }

    func testPollingAdaptsAndRecovers() {
        let settings = PerformanceSettings()
        var clock = PollingClock()
        let initial = Date(timeIntervalSince1970: 1)
        let wait = BatchStatus(status: "QUEUED", stageLabel: "", analysisMode: .hd, totalCount: 3, progress: 0, error: nil)
        for _ in 0..<20 { _ = clock.tick(wait, settings: settings, now: initial) }
        let late = clock.tick(wait, settings: settings, now: initial.addingTimeInterval(601))
        XCTAssertTrue(late.stalled)
        XCTAssertEqual(late.seconds, 12)
        let active = BatchStatus(status: "RUNNING_L1", stageLabel: "", analysisMode: .hd, totalCount: 3, progress: 1, error: nil)
        let resumed = clock.tick(active, settings: settings, now: initial.addingTimeInterval(602))
        XCTAssertFalse(resumed.stalled)
        XCTAssertEqual(resumed.seconds, 1.5)
    }

    func testBoundedConcurrencyAndCancelledWaiter() async throws {
        actor Counter {
            var active = 0
            var peak = 0
            func enter() { active += 1; peak = max(peak, active) }
            func leave() { active -= 1 }
        }
        let counter = Counter()
        let slots = ConcurrencyLimiter(count: 2)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await slots.withSlot {
                        await counter.enter()
                        try await Task.sleep(for: .milliseconds(5))
                        await counter.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let peak = await counter.peak
        XCTAssertEqual(peak, 2)
        let one = ConcurrencyLimiter(count: 1)
        try await one.withSlot {
            let blocked = Task { try await one.withSlot { XCTFail("已取消的等待者不得发起上传") } }
            await Task.yield()
            blocked.cancel()
        }
        let result = try await one.withSlot { 1 }
        XCTAssertEqual(result, 1)
    }
}
