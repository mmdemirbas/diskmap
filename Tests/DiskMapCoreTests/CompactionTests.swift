import XCTest
import DiskMapCore
@testable import DiskMapScan

/// The live tree's compaction, from the tree's side: when it is due, what it
/// waits for, and what it refuses. The fuzz suite checks the tree it leaves
/// against a fresh scan; the app-side holders are in `CompactionFlowTests`.
final class CompactionTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: fm.temporaryDirectory.path)
            .appendingPathComponent("dmcompact-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: canonicalPath(root.path) ?? root.path)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func write(_ path: String, _ bytes: Int) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    private func tree() -> LiveTree {
        LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: root.path)))
    }

    private func event(_ path: String) -> RawPath { RawPath(root.appendingPathComponent(path).path) }

    /// A folder of twenty files, and one more added: the relist rebuilds the
    /// block, so twenty-one rows are appended and twenty die.
    private func churn(_ tree: LiveTree, rounds: Int) throws {
        for i in 0..<20 { try write("busy/f\(i).bin", 100) }
        tree.flushNow(events: [event("busy")])
        for round in 0..<rounds {
            try write("busy/new\(round).bin", 100)
            tree.flushNow(events: [event("busy/new\(round).bin")])
        }
    }

    // MARK: - When it is due

    func testTheThresholdIsDeadRowsAgainstLiveOnesWithAFloor() {
        let policy = LiveTree.CompactionPolicy.standard
        XCTAssertEqual(policy.floor, 1_000_000)
        XCTAssertEqual(policy.ratio, 0.5)
        // Under the floor nothing is due, however lopsided.
        XCTAssertFalse(policy.isDue(dead: 999_999, live: 10))
        // Past the floor, half the live tree.
        XCTAssertTrue(policy.isDue(dead: 1_000_000, live: 2_000_000))
        XCTAssertFalse(policy.isDue(dead: 7_000_000, live: 15_500_000))
        XCTAssertTrue(policy.isDue(dead: 7_750_000, live: 15_500_000))
        // Nothing dead is never due, even with a floor of zero.
        XCTAssertFalse(LiveTree.CompactionPolicy(floor: 0, ratio: 0).isDue(dead: 0, live: 5))
    }

    func testATreeAsksOnceItIsDueAndNotBefore() throws {
        try write("quiet/a.bin", 10)
        let tree = tree()
        tree.compactionPolicy = .init(floor: 50, ratio: 0.5)
        let asked = Counter()
        tree.onCompactionDue = { asked.bump() }

        try churn(tree, rounds: 1)
        XCTAssertFalse(tree.compactionDue)
        XCTAssertEqual(asked.value, 0, "asked with \(tree.deadNodes) dead rows")

        try churn(tree, rounds: 4)
        XCTAssertTrue(tree.compactionDue)
        XCTAssertGreaterThan(asked.value, 0)

        XCTAssertNotNil(tree.compactNow())
        XCTAssertFalse(tree.compactionDue)
        XCTAssertEqual(tree.deadNodes, 0)
    }

    /// The point of it: under steady churn the store stays near the size of
    /// the tree instead of growing by a folder's worth of rows per event.
    func testUnderChurnTheStoreStaysBounded() throws {
        let tree = tree()
        tree.compactionPolicy = .init(floor: 100, ratio: 0.5)
        tree.onCompactionDue = { [weak tree] in
            DispatchQueue.global().async { tree?.compactNow() }
        }
        try churn(tree, rounds: 120)
        // The last compaction is asynchronous; let it land.
        let deadline = Date().addingTimeInterval(5)
        while tree.compactionDue, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let (rows, live) = tree.withStore { ($0.count, reachable($0).count) }
        XCTAssertGreaterThan(tree.epoch, 1)
        XCTAssertLessThanOrEqual(rows, live + max(100, live / 2) + 230,
                                 "\(rows) rows for a tree of \(live)")
        // Without compaction, 120 relists of a 20-plus-entry folder append
        // over three thousand rows.
        XCTAssertLessThan(rows, 1_000)
    }

    // MARK: - What it waits for and what it refuses

    func testFlushesWaitForAPreparedCompactionAndRunAfterIt() throws {
        let tree = tree()
        try churn(tree, rounds: 3)
        let prepared = try prepare(tree)

        try write("late.bin", 7)
        tree.flushNow(events: [event("late.bin")])
        XCTAssertNil(tree.withStore { $0.find(path: root.appendingPathComponent("late.bin").path) },
                     "a flush ran while a compaction was prepared against the tree before it")

        guard case .committed = tree.tryCommit(prepared) else { return XCTFail("not committed") }
        tree.flushNow(events: [])
        XCTAssertNotNil(tree.withStore { $0.find(path: root.appendingPathComponent("late.bin").path) },
                        "the event that waited was lost")
    }

    func testACompactionMadeBeforeTheTreeChangedIsDropped() throws {
        let tree = tree()
        try churn(tree, rounds: 3)
        let victim = try XCTUnwrap(tree.withStore {
            $0.find(path: root.appendingPathComponent("busy/f3.bin").path)
        })
        let prepared = try prepare(tree)
        let epoch = tree.epoch
        // What a trash on the main thread does while the copy waits.
        tree.markRemoved(victim)
        guard case .stale = tree.tryCommit(prepared) else { return XCTFail("a stale copy went in") }
        XCTAssertEqual(tree.epoch, epoch)
        XCTAssertTrue(tree.withStore { $0.isGone(victim) })
        // And the tree is free for the next one.
        XCTAssertNotNil(tree.compactNow())
    }

    func testADiscardedCompactionChangesNothingAndReleasesTheFlushes() throws {
        let tree = tree()
        try churn(tree, rounds: 3)
        let rows = tree.withStore { $0.count }
        let prepared = try prepare(tree)
        try write("later.bin", 3)
        tree.flushNow(events: [event("later.bin")])
        tree.discard(prepared)
        tree.flushNow(events: [])
        XCTAssertEqual(tree.epoch, 0)
        XCTAssertNotNil(tree.withStore { $0.find(path: root.appendingPathComponent("later.bin").path) })
        XCTAssertGreaterThan(tree.withStore { $0.count }, rows)
    }

    func testCompactionRecordsCountsAndDurationsOnly() throws {
        let tree = tree()
        try churn(tree, rounds: 3)
        let prepared = try prepare(tree)
        let fields = LiveTree.compactionFields(prepared, commitSeconds: 0.002)
        XCTAssertEqual(Set(fields.keys), ["before", "after", "dead", "prepareMs", "commitMs"])
        for (key, value) in fields {
            switch value {
            case .int, .double: break
            case .text, .flag: XCTFail("\(key) is not a count or a duration")
            }
        }
        tree.discard(prepared)
    }

    private func prepare(_ tree: LiveTree) throws -> LiveTree.PreparedCompaction {
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        tree.prepareCompaction { box.value = $0; done.signal() }
        done.wait()
        return try XCTUnwrap(box.value)
    }
}

private final class Box: @unchecked Sendable { var value: LiveTree.PreparedCompaction? }

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
