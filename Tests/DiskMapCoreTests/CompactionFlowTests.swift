import DiskMapCore
import XCTest
@testable import DiskMapApp
@testable import DiskMapScan

/// A compaction from the app's side: everything that holds a node id comes
/// out of it naming the same file, and nothing that was started before it
/// acts on the tree after it.
///
/// Each case makes dead rows at the low end of the store first — a file
/// added at the top folder rebuilds its child block, and the old block was
/// among the first rows the scan wrote — so a compaction renumbers every row
/// the case holds, and a holder that was not remapped would point elsewhere.
@MainActor
final class CompactionFlowTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmcompactflow-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func write(_ path: String, _ bytes: Int, fill: UInt8 = 0) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: fill, count: bytes).write(to: url)
    }

    /// Two sets of copies, a folder with something in it, and a big file.
    private func ready() throws -> AppModel {
        try write("keep/a.bin", 2_000_000)
        try write("spare/a.bin", 2_000_000)
        try write("keep/b.bin", 2_100_000, fill: 1)
        try write("spare/b.bin", 2_100_000, fill: 1)
        try write("deep/inner/c.txt", 300)
        try write("big.bin", 3_000_000)
        let model = AppModel()
        model.adopt(LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: root.path))))
        return model
    }

    private func node(_ model: AppModel, _ path: String) throws -> Int32 {
        try XCTUnwrap(model.tree?.withStore {
            $0.find(path: self.root.appendingPathComponent(path).path)
        })
    }

    /// The last two components: the temporary folder is reached by more
    /// than one name, so a prefix cannot be cut off by length.
    private func short(_ model: AppModel, _ id: Int32) -> String {
        model.tree!.withStore { store in
            guard id >= 0, id < Int32(store.count) else { return "<out of range>" }
            return store.path(id).split(separator: "/").suffix(2).joined(separator: "/")
        }
    }

    private func shorts(_ model: AppModel, _ ids: some Sequence<Int32>) -> Set<String> {
        Set(ids.map { short(model, $0) })
    }

    /// Dead rows at the bottom of the store: the top folder's block, rebuilt
    /// a few times.
    private func churnTheTop(_ model: AppModel) throws {
        for i in 0..<3 {
            try write("top\(i).txt", 10)
            model.tree?.refresh(directory: root.path)
        }
        XCTAssertGreaterThan(model.tree?.deadNodes ?? 0, 0)
    }

    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: - Holders come through naming the same files

    func testTicksSelectionHistoryAndOpenMatchesNameTheSameFilesAfterACompaction() throws {
        let model = try ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        XCTAssertEqual(model.duplicates.count, 2)
        model.setChecked([try node(model, "spare/a.bin"), try node(model, "spare/b.bin")], going: true)
        model.setAllMatchesOpen(true)
        model.enter(try node(model, "deep"))
        model.toggleExpanded(try node(model, "deep/inner"))
        model.select(try node(model, "deep/inner"))
        try churnTheTop(model)

        let ticks = shorts(model, model.checked)
        let tickIDs = model.checked
        let selected = short(model, model.selection!)
        let folder = short(model, model.currentDirectory)
        let opened = shorts(model, model.expanded)
        let rows = Set(model.duplicates.map { Set($0.copies.map(\.path)) })
        let bytes = model.checkedBytes
        let epoch = model.treeEpoch

        XCTAssertTrue(model.compactNow())

        XCTAssertEqual(model.treeEpoch, epoch + 1)
        XCTAssertNotEqual(model.checked, tickIDs, "the case did not renumber anything")
        XCTAssertEqual(shorts(model, model.checked), ticks)
        XCTAssertEqual(model.checkedBytes, bytes)
        XCTAssertEqual(short(model, try XCTUnwrap(model.selection)), selected)
        XCTAssertEqual(model.selectedInfo.map { $0.path.hasSuffix("deep/inner") }, true)
        XCTAssertEqual(short(model, model.currentDirectory), folder)
        XCTAssertEqual(shorts(model, model.expanded), opened)
        // Every report row's ids name the paths written beside them.
        XCTAssertEqual(Set(model.duplicates.map { Set($0.copies.map(\.path)) }), rows)
        for copy in model.duplicates.flatMap(\.copies) {
            XCTAssertEqual(model.tree!.withStore { $0.path(copy.id) }, copy.path)
        }
        XCTAssertTrue(model.allMatchesOpen, "open matches lost their keys")
        // History: back is where it was.
        model.goBack()
        XCTAssertEqual(model.currentDirectory, 0)
        // And the next report of the top folder, computed in the new
        // numbering, agrees on the keys.
        model.refreshSummarySync()
        XCTAssertEqual(model.duplicates.count, 2)
        XCTAssertTrue(model.allMatchesOpen, "the reload computed different keys for the same matches")
    }

    func testAVerdictNamesTheSameMatchAfterACompaction() throws {
        let model = try ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        let match = try XCTUnwrap(model.duplicates.first { $0.name == "a.bin" })
        model.verifyMatch(id: match.id, nodes: match.copies.map(\.id))
        spin(10) { model.verifications[match.id]?.outcome != nil }
        XCTAssertEqual(model.verifications[match.id]?.outcome?.identical, true)
        try churnTheTop(model)

        XCTAssertTrue(model.compactNow())

        let moved = try XCTUnwrap(model.duplicates.first { $0.name == "a.bin" })
        XCTAssertNotEqual(moved.id, match.id, "the case did not renumber anything")
        XCTAssertEqual(model.verifications[moved.id]?.outcome?.identical, true)
        model.refreshSummarySync()
        let reloaded = try XCTUnwrap(model.duplicates.first { $0.name == "a.bin" })
        XCTAssertEqual(reloaded.id, moved.id)
        XCTAssertEqual(model.verifications[reloaded.id]?.outcome?.identical, true,
                       "the verdict did not outlive the report after the compaction")
    }

    func testTotalsAreUnchangedByACompaction() throws {
        let model = try ready()
        try churnTheTop(model)
        let tree = try XCTUnwrap(model.tree)
        let before = tree.withStore { ($0.totalLogical[0], $0.totalPhysical[0], $0.count) }
        let folder = tree.withStore { s in s.totalPhysical[Int(s.find(path: root.appendingPathComponent("keep").path)!)] }

        XCTAssertTrue(model.compactNow())

        let after = tree.withStore { ($0.totalLogical[0], $0.totalPhysical[0], $0.count) }
        XCTAssertEqual(after.0, before.0)
        XCTAssertEqual(after.1, before.1)
        XCTAssertLessThan(after.2, before.2)
        XCTAssertEqual(tree.withStore { s in s.totalPhysical[Int(s.find(path: root.appendingPathComponent("keep").path)!)] },
                       folder)
    }

    // MARK: - Nothing from before acts on the tree after

    /// The sheet asked about one file; the tree was compacted under it by
    /// something that did not remap the sheet. Confirming must not trash
    /// whatever row now holds that number.
    func testAnIDFromBeforeACompactionIsRefusedByTheSingleTrash() throws {
        let model = try ready()
        try churnTheTop(model)
        let victim = try node(model, "big.bin")
        model.requestTrash(victim)
        XCTAssertNotNil(model.pendingTrash)

        // The tree alone, as a holder nobody remapped would see it.
        XCTAssertNotNil(model.tree?.compactNow())
        XCTAssertNotEqual(short(model, victim), "\(root.lastPathComponent)/big.bin",
                          "the old id still names the file; the case proves nothing")

        model.confirmPendingTrash()

        XCTAssertTrue(model.undoStack.isEmpty, "something was trashed on an old id")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("big.bin").path))
        for name in ["keep/a.bin", "spare/a.bin", "keep/b.bin", "spare/b.bin", "deep/inner/c.txt"] {
            XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(name).path), name)
        }
        XCTAssertEqual(model.toast, L10n.shared[.selectionChanged])
    }

    func testAnIDFromBeforeACompactionIsRefusedByTheBulkTrash() throws {
        let model = try ready()
        try churnTheTop(model)
        model.setChecked([try node(model, "big.bin")], going: true)
        model.requestBulkTrash()
        XCTAssertNotNil(model.reviewPlan)

        XCTAssertNotNil(model.tree?.compactNow())
        model.confirmBulkTrash()

        XCTAssertTrue(model.undoStack.isEmpty, "something was trashed on an old id")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("big.bin").path))
    }

    /// The path check stands on its own: an id that now names another file
    /// is not trashed even when the epoch matches.
    func testTheTrashRefusesANodeWhosePathIsNotTheOneApproved() throws {
        let model = try ready()
        model.requestTrash(try node(model, "big.bin"))
        var pending = try XCTUnwrap(model.pendingTrash)
        pending.node = try node(model, "keep/a.bin")
        model.pendingTrash = pending
        model.confirmPendingTrash()
        XCTAssertTrue(model.undoStack.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("keep/a.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("big.bin").path))
    }

    func testAReportLoadInFlightAcrossACompactionIsDiscarded() throws {
        let model = try ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        try churnTheTop(model)
        // Another folder, so a new walk starts; started, and not yet landed:
        // the main actor is this test's until it spins the run loop.
        model.enter(try node(model, "keep"))
        XCTAssertTrue(model.summarizing)

        XCTAssertTrue(model.compactNow())
        XCTAssertFalse(model.summarizing, "the walk in flight was left standing")

        // Long enough for the cancelled walk to come back and be refused, and
        // for the refresh the compaction asked for to land.
        spin(4)
        let tree = try XCTUnwrap(model.tree)
        for file in model.largeFiles {
            XCTAssertEqual(tree.withStore { $0.path(file.id) }, file.path, "a row from the old numbering")
        }
        for copy in model.duplicates.flatMap(\.copies) {
            XCTAssertEqual(tree.withStore { $0.path(copy.id) }, copy.path, "a row from the old numbering")
        }
        XCTAssertFalse(model.largeFiles.isEmpty)
    }

    func testAVerificationInFlightAcrossACompactionIsDiscarded() throws {
        let model = try ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        let match = try XCTUnwrap(model.duplicates.first)
        try churnTheTop(model)
        model.verifyMatch(id: match.id, nodes: match.copies.map(\.id))
        XCTAssertEqual(model.compactionBlocker, .verification)

        XCTAssertTrue(model.compactNow())

        spin(3)
        XCTAssertTrue(model.verifications.isEmpty,
                      "a check started before the compaction wrote its answer after it")
        XCTAssertNil(model.compactionBlocker)
    }

    // MARK: - When it may happen

    func testTheReviewAndTheConfirmationHoldACompactionOff() throws {
        let model = try ready()
        try churnTheTop(model)
        let tree = try XCTUnwrap(model.tree)

        model.setChecked([try node(model, "big.bin")], going: true)
        model.requestBulkTrash()
        XCTAssertEqual(model.compactionBlocker, .review)
        model.compactionDue(tree)
        spin(1.5)
        XCTAssertEqual(model.treeEpoch, 0, "compacted under the review sheet")
        model.cancelBulkTrash()

        model.requestTrash(try node(model, "big.bin"))
        XCTAssertEqual(model.compactionBlocker, .trashConfirmation)
        model.compactionDue(tree)
        spin(1.5)
        XCTAssertEqual(model.treeEpoch, 0, "compacted under the trash confirmation")
        model.pendingTrash = nil

        XCTAssertNil(model.compactionBlocker)
    }

    /// The whole loop: the tree says it is due after a flush, the app
    /// prepares, commits and remaps, without anyone calling it.
    func testADueTreeIsCompactedWithoutBeingAsked() throws {
        let model = try ready()
        let tree = try XCTUnwrap(model.tree)
        tree.compactionPolicy = .init(floor: 3, ratio: 0.1)
        model.setChecked([try node(model, "big.bin")], going: true)
        let tick = shorts(model, model.checked)

        for i in 0..<4 {
            try write("top\(i).txt", 10)
            tree.flushNow(events: [RawPath(root.appendingPathComponent("top\(i).txt").path)])
        }
        spin(10) { model.treeEpoch > 0 }

        XCTAssertGreaterThan(model.treeEpoch, 0, "a due tree was never compacted")
        XCTAssertEqual(shorts(model, model.checked), tick)
        XCTAssertEqual(tree.withStore { $0.count }, tree.withStore { reachable($0).count } + tree.deadNodes)
    }
}
