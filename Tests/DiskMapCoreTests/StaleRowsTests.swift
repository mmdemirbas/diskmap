import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan
@testable import DiskMapReports

/// Lists that keep their rows while a new answer is worked out, and the ways
/// past a list's cap.
///
/// A report used to swap its rows for a spinner whenever the folder or the
/// size basis changed. The rows now stay, dimmed — which is only safe while
/// nothing in them can be acted on, so most of what is checked here is that a
/// stale row is known to be stale, and that nothing acts on one.
@MainActor
final class StaleRowsTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmstale-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func write(_ path: String, _ bytes: Int) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    private func ready() -> AppModel {
        let model = AppModel()
        model.adopt(LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: root.path))))
        return model
    }

    private func node(_ model: AppModel, _ path: String) throws -> Int32 {
        try XCTUnwrap(model.tree?.withStore {
            $0.find(path: self.root.appendingPathComponent(path).path)
        })
    }

    /// Polls the run loop until the condition holds or the deadline passes.
    private func waitUntil(_ what: String, _ holds: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !holds(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(holds(), "timed out waiting for: \(what)")
    }

    // MARK: - Largest and Types

    func testAnotherFolderKeepsTheRowsAndMarksThemStale() throws {
        try write("a/big.bin", 900_000)
        try write("b/other.bin", 400_000)
        let model = ready()
        let tree = try XCTUnwrap(model.tree)
        let reports = model.reports
        reports.loadSynchronously(tree: tree, root: 0, physical: true,
                                  includeDuplicates: false, cache: SignatureCache())
        let before = reports.largeFiles.map(\.id)
        XCTAssertFalse(before.isEmpty, "nothing to keep")
        XCTAssertFalse(reports.stale)

        reports.load(tree: tree, root: try node(model, "b"), physical: true,
                     includeDuplicates: false, cache: SignatureCache())

        XCTAssertTrue(reports.summarizing)
        XCTAssertTrue(reports.stale, "rows for the folder just left did not read as stale")
        XCTAssertEqual(reports.largeFiles.map(\.id), before, "the rows went blank while waiting")

        waitUntil("the new folder's rows") { !reports.summarizing }
        XCTAssertFalse(reports.stale)
        XCTAssertEqual(reports.largeFiles.map(\.name), ["other.bin"])
    }

    func testTheOtherSizeIsAnotherQuestion() throws {
        try write("a/big.bin", 900_000)
        let model = ready()
        let tree = try XCTUnwrap(model.tree)
        model.reports.loadSynchronously(tree: tree, root: 0, physical: true,
                                        includeDuplicates: false, cache: SignatureCache())

        model.reports.load(tree: tree, root: 0, physical: false,
                           includeDuplicates: false, cache: SignatureCache())

        XCTAssertTrue(model.reports.stale, "rows counted on disk read as current for apparent sizes")
        waitUntil("the apparent-size rows") { !model.reports.summarizing }
    }

    /// Asking for copies as well is a longer walk over the same folder, not a
    /// different answer for the largest files: those rows stay live.
    func testAskingForCopiesTooDoesNotMakeTheLargestFilesStale() throws {
        try write("a/big.bin", 900_000)
        let model = ready()
        let tree = try XCTUnwrap(model.tree)
        model.reports.loadSynchronously(tree: tree, root: 0, physical: true,
                                        includeDuplicates: false, cache: SignatureCache())

        model.reports.load(tree: tree, root: 0, physical: true,
                           includeDuplicates: true, cache: SignatureCache())

        XCTAssertTrue(model.reports.summarizing)
        XCTAssertFalse(model.reports.stale)
        waitUntil("the copies") { !model.reports.summarizing }
    }

    // MARK: - Free up space

    private func buildOutput() throws -> AppModel {
        for project in ["one", "two", "three", "four", "five"] {
            try write("\(project)/node_modules/pkg/blob.bin",
                      10_000 * (project.count + 1))
        }
        try write("elsewhere/node_modules/x/blob.bin", 30_000)
        let model = ready()
        var floor = Cleanup.Thresholds()
        floor.suggestion = 1_000; floor.installer = 1_000; floor.staleFile = 1_000
        floor.maxItems = 2
        model.cleanupThresholds = floor
        return model
    }

    func testSuggestionsForAnotherFolderAreStaleAndCannotBeReviewed() throws {
        let model = try buildOutput()
        let tree = try XCTUnwrap(model.tree)
        model.space.loadSynchronously(tree: tree, root: 0, cache: SignatureCache())
        let shown = try XCTUnwrap(model.suggestions.first { $0.kind == .buildOutput })
        XCTAssertFalse(model.suggestionsStale)

        model.space.load(tree: tree, root: try node(model, "elsewhere"),
                         cache: SignatureCache(), excluding: [])

        XCTAssertTrue(model.suggestionsStale)
        XCTAssertFalse(model.suggestions.isEmpty, "the list went blank while waiting")
        model.review(shown)
        XCTAssertTrue(model.checked.isEmpty, "a stale suggestion ticked its items")
        XCTAssertNil(model.reviewing, "a stale suggestion opened a review")

        waitUntil("this folder's suggestions") { !model.suggestionsLoading }
        XCTAssertFalse(model.suggestionsStale)
    }

    /// "The largest 2 of 6" used to say the list was partial and offer no way
    /// to see the rest. Each press now adds a page, from the largest down.
    func testTheRestOfACappedSuggestionCanBeShown() throws {
        let model = try buildOutput()
        let tree = try XCTUnwrap(model.tree)
        model.space.loadSynchronously(tree: tree, root: 0, cache: SignatureCache())
        var build = try XCTUnwrap(model.suggestions.first { $0.kind == .buildOutput })
        XCTAssertEqual(build.itemCount, 2)
        XCTAssertEqual(build.omitted, 4)

        model.showMoreSuggested(.buildOutput)
        build = try XCTUnwrap(model.suggestions.first { $0.kind == .buildOutput })
        XCTAssertEqual(build.itemCount, 4)
        XCTAssertEqual(build.omitted, 2)
        let sizes = tree.withStore { store in build.nodes.map { store.totalPhysical[Int($0)] } }
        XCTAssertEqual(sizes, sizes.sorted(by: >), "a page went in out of order")

        // The longer list survives a refresh of the same folder.
        model.space.load(tree: tree, root: 0, cache: SignatureCache(), excluding: [], quiet: true)
        waitUntil("the refresh") { !model.suggestionsLoading && !model.suggestionsStale }
        waitUntil("the refreshed list") {
            model.suggestions.first { $0.kind == .buildOutput }?.itemCount == 4
        }
    }

    func testAPageNeverProposesSomethingThatHasGone() throws {
        let model = try buildOutput()
        let tree = try XCTUnwrap(model.tree)
        model.space.loadSynchronously(tree: tree, root: 0, cache: SignatureCache())
        let build = try XCTUnwrap(model.suggestions.first { $0.kind == .buildOutput })
        let gone = try XCTUnwrap(build.rest.first)
        tree.withStore { $0.flags[Int(gone)] |= NodeFlags.removed.rawValue }

        let next = tree.withStore { Cleanup.extend(build, by: 2, store: $0) }

        XCTAssertFalse(next.nodes.contains(gone))
        XCTAssertEqual(next.itemCount, 4, "the page did not reach past the removed node")
        XCTAssertEqual(next.omitted, 1)
    }

}
