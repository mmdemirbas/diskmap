import DiskMapCore
import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan

/// Starting, cancelling and replacing a scan, and the state that has to go with
/// each of those.
@MainActor
final class ScanLifecycleTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmscan-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        try Data(count: 500_000).write(to: root.appendingPathComponent("a/one.bin"))
        try Data(count: 20_000).write(to: root.appendingPathComponent("two.bin"))
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func cancelledResult() -> ScanResult {
        var stats = ScanStats()
        stats.cancelled = true
        return ScanResult(store: NodeStore(), stats: stats, roots: [], rejectedRoots: [])
    }

    private func ready() -> AppModel {
        let model = AppModel()
        model.adopt(LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: root.path))))
        return model
    }

    /// Cancelling is cooperative: the walk keeps going until it notices, then
    /// delivers a partial result and calls back. That callback used to answer
    /// for whoever was listening at the time, so a scan started afterwards had
    /// its scanner handle cleared and the screen pushed back to the chooser
    /// while it was still running.
    func testACancelledScanCannotSpeakForTheOneThatReplacedIt() throws {
        let model = ready()
        model.scanTargets = [root.path]

        model.scan()                        // A
        XCTAssertTrue(model.isScanning)
        let stale = model.scanGeneration

        model.cancelScan()                  // A is now nobody's scan
        XCTAssertNotEqual(model.scanGeneration, stale)

        model.scan()                        // B
        let live = model.scanGeneration
        XCTAssertTrue(model.isScanning)

        // A finishes late, cancelled, and must be ignored entirely.
        model.applyResult(cancelledResult(), from: stale)
        XCTAssertTrue(model.isScanning, "a superseded scan pushed the UI back to the chooser")
        XCTAssertEqual(model.scanGeneration, live)

        // B's own cancellation still counts.
        model.applyResult(cancelledResult(), from: live)
        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(model.phase, .idle)
    }

    /// The same for progress: a stale scan reporting its path made the screen
    /// show one volume's progress while another was being measured.
    func testAStaleScanCannotReportProgress() throws {
        let model = ready()
        model.scan()
        let stale = model.scanGeneration
        model.cancelScan()
        model.scan()

        model.applyProgress(ScanProgressSnapshot(nodes: 1, directories: 1, bytes: 1,
                                                 path: "/stale/volume", fraction: 0.5),
                            from: stale)
        if case .scanning(let p) = model.phase {
            XCTAssertNotEqual(p.path, "/stale/volume")
        } else {
            XCTFail("expected to still be scanning")
        }
        model.cancelScan()
    }

    /// Measuring something else must not carry anything over. Node indices mean
    /// nothing across two scans, and the tick list is the one that feeds the
    /// Trash — a stale index there is a wrong file moved.
    func testANewScanDropsEverythingTiedToTheOldTree() throws {
        let model = ready()
        model.toggleChecked(model.rows[0].id)
        model.expanded.insert(model.rows[0].id)
        model.filterText = "one"
        XCTAssertFalse(model.checked.isEmpty)
        XCTAssertFalse(model.rows.isEmpty)

        model.newScan()

        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(model.checked.isEmpty, "a tick list outliving its tree can trash the wrong file")
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertTrue(model.expanded.isEmpty)
        XCTAssertTrue(model.breadcrumb.isEmpty)
        XCTAssertTrue(model.undoStack.isEmpty)
        XCTAssertEqual(model.filterText, "")
        XCTAssertEqual(model.currentDirectory, 0)
        XCTAssertNil(model.stats)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.reconciliation)
        XCTAssertFalse(model.liveActive)
    }

    /// Going back to the chooser must leave it usable: the targets the user
    /// picked are still there to be changed, not silently re-run.
    func testANewScanKeepsTheChosenTargetsToEdit() throws {
        let model = ready()
        model.scanTargets = [root.path]
        model.newScan()
        XCTAssertEqual(model.scanTargets, [root.path])
    }

    /// Stopping keeps listening to the scan it stopped, so the partial result
    /// that follows is shown rather than thrown away.
    func testStoppingAScanKeepsListeningForWhatItFound() throws {
        let model = AppModel()
        model.scanTargets = [root.path]
        model.scan()
        let generation = model.scanGeneration
        model.stopScanning()
        XCTAssertTrue(model.stopping)
        XCTAssertEqual(model.scanGeneration, generation, "the stopped scan was abandoned")
    }

    /// What a stopped scan had reached is shown, marked as incomplete, and the
    /// tools that would be wrong on half a tree are held back.
    func testAStoppedScanShowsWhatItReachedAndSaysItIsIncomplete() throws {
        // No scan is started here: a real one would deliver its own complete
        // result for the same generation and replace the one under test.
        let model = AppModel()
        model.scanTargets = [root.path]
        let whole = DiskScanner().scan(ScanOptions(rootPath: root.path))
        var stats = whole.stats
        stats.cancelled = true
        stats.unscannedDirectories = 3
        let result = ScanResult(store: whole.store, stats: stats, roots: whole.roots,
                                rejectedRoots: whole.rejectedRoots)

        model.applyResult(result, from: model.scanGeneration)

        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.scanIsPartial)
        XCTAssertFalse(model.stopping)
        XCTAssertNotNil(model.tree)
        XCTAssertNil(model.compare.alreadyScanned,
                     "a comparison could be answered from half a tree")
        model.open(.duplicates)
        model.refreshSummarySync()
        XCTAssertTrue(model.matchGroups.isEmpty, "copies were worked out from half a tree")
    }

    /// The walk marks what it was stopped before reaching, so a partial tree
    /// can tell an empty folder from one nobody looked in.
    func testAStoppedWalkMarksTheFoldersItNeverOpened() throws {
        let scanner = DiskScanner()
        scanner.cancelToken.cancel()
        let result = scanner.scan(ScanOptions(rootPath: root.path))
        XCTAssertTrue(result.stats.cancelled)
        XCTAssertGreaterThan(result.stats.unscannedDirectories, 0)
        XCTAssertTrue(result.store.flagSet(0).contains(.notScanned))
    }

    // MARK: - Carrying on a scan that was stopped

    /// A full scan with one folder turned back into what a stopped scan would
    /// have left: marked, childless, and its bytes out of every total above.
    private func partial(forgetting name: String) throws -> (tree: LiveTree, whole: ScanStats) {
        let result = DiskScanner().scan(ScanOptions(rootPath: root.path))
        let store = result.store
        let node = try XCTUnwrap(store.find(path: root.appendingPathComponent(name).path))
        let (logical, physical) = (store.totalLogical[Int(node)], store.totalPhysical[Int(node)])
        store.childCount[Int(node)] = 0
        store.totalLogical[Int(node)] = 0
        store.totalPhysical[Int(node)] = 0
        store.propagate(from: node, logical: -logical, physical: -physical)
        store.flags[Int(node)] |= NodeFlags.notScanned.rawValue
        var stats = result.stats
        stats.cancelled = true
        stats.unscannedDirectories = 1
        stats.totalLogical = store.totalLogical[0]
        stats.totalPhysical = store.totalPhysical[0]
        let tree = LiveTree(result: ScanResult(store: store, stats: stats, roots: result.roots,
                                               rejectedRoots: [], inodes: result.inodes))
        return (tree, result.stats)
    }

    /// Carrying on walks what was left and nothing else, and ends with the
    /// tree a full scan would have produced.
    func testCarryingOnFillsInWhatTheStoppedScanNeverReached() throws {
        let (tree, whole) = try partial(forgetting: "a")
        XCTAssertNil(tree.withStore { $0.find(path: self.root.appendingPathComponent("a/one.bin").path) })

        tree.resumeScan(cancel: CancelToken(), threadCount: 2)

        let stats = tree.stats
        XCTAssertFalse(stats.cancelled)
        XCTAssertEqual(stats.unscannedDirectories, 0)
        XCTAssertEqual(stats.totalLogical, whole.totalLogical)
        XCTAssertEqual(stats.totalPhysical, whole.totalPhysical)
        tree.withStore { store in
            XCTAssertEqual(store.totalLogical[0], whole.totalLogical)
            guard let folder = store.find(path: self.root.appendingPathComponent("a").path) else {
                return XCTFail("the folder is not in the tree")
            }
            XCTAssertFalse(store.flagSet(folder).contains(.notScanned))
            XCTAssertEqual(store.totalLogical[Int(folder)], 500_000)
            XCTAssertNotNil(store.find(path: self.root.appendingPathComponent("a/one.bin").path))
            XCTAssertNotNil(store.find(path: self.root.appendingPathComponent("two.bin").path),
                            "what was already measured did not survive")
        }
    }

    /// A scan stopped before it opened anything can be carried on from the
    /// root itself.
    func testCarryingOnFromAScanStoppedBeforeItStarted() throws {
        let stopped = DiskScanner()
        stopped.cancelToken.cancel()
        let tree = LiveTree(result: stopped.scan(ScanOptions(rootPath: root.path)))
        let whole = DiskScanner().scan(ScanOptions(rootPath: root.path)).stats

        tree.resumeScan(cancel: CancelToken(), threadCount: 2)

        XCTAssertFalse(tree.stats.cancelled)
        XCTAssertEqual(tree.stats.totalLogical, whole.totalLogical)
        XCTAssertEqual(tree.stats.files, whole.files)
    }

    /// The real thing rather than a constructed one: a walk of a large system
    /// folder stopped part-way, carried on, and held to what an uninterrupted
    /// walk of the same folder finds.
    func testAWalkStoppedPartWayAndCarriedOnMatchesOneThatWasNot() throws {
        let folder = "/usr/share"
        let whole = DiskScanner().scan(ScanOptions(rootPath: folder))
        try XCTSkipUnless(whole.stats.files > 5_000, "not enough there to stop part-way through")

        let scanner = DiskScanner()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { scanner.cancelToken.cancel() }
        let stopped = scanner.scan(ScanOptions(rootPath: folder))
        try XCTSkipUnless(stopped.stats.unscannedDirectories > 0,
                          "the walk finished before it could be stopped")
        XCTAssertLessThan(stopped.stats.files, whole.stats.files)

        let tree = LiveTree(result: stopped)
        tree.resumeScan(cancel: CancelToken(), threadCount: 4)

        let stats = tree.stats
        XCTAssertFalse(stats.cancelled)
        XCTAssertEqual(stats.unscannedDirectories, 0)
        XCTAssertEqual(stats.files, whole.stats.files)
        XCTAssertEqual(stats.directories, whole.stats.directories)
        XCTAssertEqual(stats.totalLogical, whole.stats.totalLogical)
        XCTAssertEqual(stats.totalPhysical, whole.stats.totalPhysical)
        print("resume check: stopped at \(stopped.stats.files) of \(whole.stats.files) files, "
              + "\(stopped.stats.unscannedDirectories) folders left")
    }

    /// Stopped again before it got anywhere, the tree is still a partial one
    /// and still says which folder it knows nothing about.
    func testCarryingOnCanItselfBeStopped() throws {
        let (tree, _) = try partial(forgetting: "a")
        let token = CancelToken()
        token.cancel()

        tree.resumeScan(cancel: token, threadCount: 2)

        XCTAssertTrue(tree.stats.cancelled)
        XCTAssertEqual(tree.stats.unscannedDirectories, 1)
    }

    /// The parent of a folder nobody opened is relisted — a file appears
    /// beside it. The folder is still one nobody opened.
    func testAFolderNobodyOpenedStaysMarkedWhenItsParentIsRelisted() throws {
        let (tree, _) = try partial(forgetting: "a")
        try Data(count: 10).write(to: root.appendingPathComponent("three.bin"))
        tree.refresh(directory: root.path)

        let flagged = tree.withStore { store -> Bool in
            guard let folder = store.find(path: self.root.appendingPathComponent("a").path)
            else { return false }
            return store.flagSet(folder).contains(.notScanned)
        }
        XCTAssertTrue(flagged, "the folder turned into an ordinary empty one")
    }

    /// In the app: carrying on ends with a scan that is no longer partial, and
    /// the things held back on a partial one are wired again.
    func testTheAppCarriesOnAndStopsBeingPartial() throws {
        let (tree, whole) = try partial(forgetting: "a")
        let model = AppModel()
        model.adopt(tree)
        XCTAssertTrue(model.scanIsPartial)
        XCTAssertNil(model.compare.alreadyScanned)

        model.resumeScan()
        XCTAssertNotNil(model.resuming)
        let deadline = Date().addingTimeInterval(10)
        while model.resuming != nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertNil(model.resuming)
        XCTAssertFalse(model.scanIsPartial)
        XCTAssertEqual(model.stats?.totalLogical, whole.totalLogical)
        XCTAssertNotNil(model.compare.alreadyScanned)
    }

    /// Scanning again from a finished scan asks first; from nothing it starts.
    func testScanningAgainAsksOnlyWhenThereIsAScanToLose() throws {
        let model = ready()
        model.scanTargets = [root.path]
        model.requestRescan()
        XCTAssertNotNil(model.pendingRescan)
        XCTAssertFalse(model.isScanning, "the scan on screen was thrown away without asking")
        model.rescan()
        XCTAssertNil(model.pendingRescan)
        XCTAssertTrue(model.isScanning)
        model.cancelScan()
    }

    // MARK: - What must not survive a rescan

    private func write(_ path: String, _ bytes: Int) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    private func scanned() -> AppModel {
        let model = AppModel()
        model.clearTargets()
        model.addTargets([root])
        model.scanSynchronously()
        return model
    }

    /// A node id means nothing across two scans: index 4,000 in the new tree is
    /// whatever now happens to sit there. Measuring again is not measuring
    /// something else, so most of the screen is kept — but anything holding
    /// node ids has to go, and the flat table's rows lead to Reveal, to the
    /// map, and to the Trash.
    func testRescanningDropsRowsThatNameNodesFromTheOldTree() throws {
        let model = scanned()
        model.open(.files)
        model.files.reloadSynchronously(in: try XCTUnwrap(model.tree))
        XCTAssertFalse(model.files.page.rows.isEmpty, "nothing to go stale")

        // The disk moves on, and the tree is measured again.
        try fm.removeItem(at: root.appendingPathComponent("two.bin"))
        try write("c/three.bin", 900_000)
        model.scanSynchronously()

        XCTAssertTrue(model.files.page.rows.isEmpty,
                      "the table still lists rows built from the previous tree")
    }

    /// The tick list is the one that feeds the bulk Trash, so a stale entry
    /// there is a stale entry pointed at a delete.
    func testRescanningClearsTheTickList() throws {
        let model = scanned()
        let node = try XCTUnwrap(model.tree?.withStore {
            $0.find(path: root.appendingPathComponent("two.bin").path)
        })
        model.checked = [node]

        model.scanSynchronously()

        XCTAssertTrue(model.checked.isEmpty,
                      "a tick from the previous tree survived into this one")
    }

    /// Cleanup suggestions name nodes too, and every one of them is a proposal
    /// to remove something.
    func testRescanningDropsSuggestionsFromTheOldTree() throws {
        // Build output is the cheapest suggestion to produce: a folder the
        // toolchain rebuilds, recognised by name.
        try write("project/node_modules/pkg/index.js", 40_000)
        try write("project/node_modules/other/big.bin", 40_000)
        let model = scanned()
        // A fixture is smaller than anything worth suggesting in real life.
        var floor = Cleanup.Thresholds()
        floor.suggestion = 1_000; floor.installer = 1_000; floor.staleFile = 1_000
        model.cleanupThresholds = floor
        model.space.loadSynchronously(tree: try XCTUnwrap(model.tree),
                                      root: 0, cache: SignatureCache())
        XCTAssertFalse(model.suggestions.isEmpty, "no suggestions to go stale")

        model.scanSynchronously()

        XCTAssertTrue(model.suggestions.isEmpty,
                      "a proposal to delete survived, naming nodes of a tree that is gone")
    }
}
