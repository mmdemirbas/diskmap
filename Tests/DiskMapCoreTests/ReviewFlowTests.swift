import DiskMapCore
import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan

/// The path from ticking something to a plan on screen.
///
/// `TrashPlanner` has twenty-five tests and they are all about the rules. None
/// of them covers the code that decides what the planner is *given* — which
/// nodes are selected, which groups it is told about — and that is the half
/// living in the app. So the rules were well tested and their inputs were not
/// tested at all.
///
/// Nothing here moves a file. Every case stops at the plan, which is the
/// description of what would happen; carrying it out is a separate step with
/// its own re-check.
@MainActor
final class ReviewFlowTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmreview-\(UUID().uuidString)")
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

    // MARK: - A verdict outlives a refresh only while its files do

    /// Runs the run loop until the content check on this match has an answer.
    private func waitForVerdict(_ model: AppModel, _ id: Int64) {
        let deadline = Date().addingTimeInterval(10)
        while model.verifications[id]?.outcome == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// The copy report refreshes whenever the disk moves, and it used to take
    /// every verdict with it — so a check was cancelled by a change to a file
    /// that had nothing to do with it. A verdict now stays while the files it
    /// was read from are the same length and date, and goes when they are not.
    func testAVerdictStaysUntilOneOfItsFilesChanges() throws {
        try write("one/a.bin", 2_000_000)
        try write("two/a.bin", 2_000_000)
        try write("elsewhere/log.txt", 10)
        let model = ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        let match = try XCTUnwrap(model.duplicates.first ?? nil)
        let id = match.id

        model.verifyMatch(id: id, nodes: match.copies.map(\.id))
        waitForVerdict(model, id)
        XCTAssertEqual(model.verifications[id]?.outcome?.identical, true)

        // Something unrelated changes and the report is worked out again.
        try Data(count: 500).write(to: root.appendingPathComponent("elsewhere/log.txt"))
        model.tree?.refresh(directory: root.appendingPathComponent("elsewhere").path)
        model.refreshSummarySync()
        XCTAssertEqual(model.verifications[id]?.outcome?.identical, true,
                       "a change elsewhere on the disk took the verdict away")

        // One of the copies is rewritten at the same length, a day later.
        let copy = root.appendingPathComponent("two/a.bin")
        try Data(repeating: 7, count: 2_000_000).write(to: copy)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(86_400)],
                             ofItemAtPath: copy.path)
        model.tree?.refresh(directory: root.appendingPathComponent("two").path)
        model.refreshSummarySync()

        XCTAssertNil(model.verifications[id]?.outcome,
                     "identical was left standing beside a file rewritten since the check")
        XCTAssertEqual(model.verifications[id]?.changed, true)
    }

    // MARK: - A report belongs to the tree that produced it

    /// Measuring something else must take the copy report with it.
    ///
    /// A row in that report is a set of node ids, and node ids mean nothing
    /// across two scans: the same index is a different file. Leaving the rows
    /// on screen after the tree they describe has gone means the Copies tab
    /// offers, tickable, a list of paths that were computed from a disk the app
    /// is no longer looking at.
    func testMeasuringSomethingElseTakesTheCopyReportWithIt() throws {
        // Over the size floor the duplicate pass applies, or there is nothing
        // to lose and the test passes without covering anything.
        try write("one/a.bin", 2_000_000)
        try write("two/a.bin", 2_000_000)
        let model = ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        XCTAssertFalse(model.duplicates.isEmpty, "fixture produced no copies to lose")

        model.newScan()

        XCTAssertTrue(model.duplicates.isEmpty, "the copy report outlived its tree")
        XCTAssertTrue(model.folderMatches.isEmpty, "the folder matches outlived their tree")
        XCTAssertNil(model.summary)
        XCTAssertTrue(model.matchGroups.isEmpty)
    }

    /// Trashing something has to reach every tool that is open, not the one
    /// that happened to be in front.
    ///
    /// The refresh used to be conditional on the side panel showing a report,
    /// which was the whole question while copies were one of that panel's four
    /// views. Copies is a tab of its own now: with the panel on contents and
    /// that tab open, a trashed file stayed listed in it — tickable, on the
    /// screen whose rows lead back to the Trash.
    func testTrashingSomethingRefreshesTheToolsThatAreOpen() throws {
        try write("one/a.bin", 2_000_000)
        try write("two/a.bin", 2_000_000)
        let model = ready()
        model.open(.duplicates)
        // Bringing the contents pane forward is itself a reason to recompute,
        // so settle afterwards: the point of the test is what the *trash* does.
        model.panel = .contents
        model.refreshSummarySync()
        XCTAssertFalse(model.summarizing)

        let victim = try node(model, "one/a.bin")
        model.toggleChecked(victim)
        model.requestBulkTrash()
        model.confirmBulkTrash()

        // The rows stay on screen while the report is recomputed, so the
        // trashed file has to leave them at once rather than when that lands.
        let listed = Set(model.matchGroups.joined())
            .union(model.duplicates.flatMap { $0.copies.map(\.id) })
        XCTAssertFalse(listed.contains(victim),
                       "the copy report was left showing a file that has just been trashed")
    }

    // MARK: - The single item from a context menu

    /// The most-used way to delete something, and until now the only route in
    /// the app that acted without saying what it was about to do: a file under
    /// five gigabytes went straight to the Trash on one click.
    ///
    /// It is also the route easiest to hit by accident. The row under the
    /// pointer when a context menu opens is not always the row the eye was on.
    func testTrashingOneFileAsksFirstAndDoesNothingUntilAnswered() throws {
        try write("keep.bin", 4_000)
        let model = ready()
        let victim = try node(model, "keep.bin")

        model.requestTrash(victim)

        let pending = try XCTUnwrap(model.pendingTrash, "one file was trashed with no question")
        XCTAssertEqual(pending.name, "keep.bin")
        XCTAssertFalse(pending.isDirectory)
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("keep.bin").path),
                      "the file moved before the question was answered")
        XCTAssertTrue(model.undoStack.isEmpty)
    }

    func testAnsweringYesIsWhatMovesIt() throws {
        try write("go.bin", 4_000)
        let model = ready()
        model.requestTrash(try node(model, "go.bin"))

        model.confirmPendingTrash()

        XCTAssertNil(model.pendingTrash)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("go.bin").path))
        XCTAssertEqual(model.undoStack.count, 1, "nothing to undo with")
    }

    /// Cancelling has to leave the disk alone, which is the whole point of
    /// asking.
    func testAnsweringNoLeavesItWhereItIs() throws {
        try write("stay.bin", 4_000)
        let model = ready()
        model.requestTrash(try node(model, "stay.bin"))

        model.pendingTrash = nil

        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("stay.bin").path))
        XCTAssertTrue(model.undoStack.isEmpty)
    }

    /// The planner still runs before the question is asked. Being told a folder
    /// cannot be removed is only useful while it is still a question.
    func testSomethingTheRulesRefuseIsNeverEvenAskedAbout() throws {
        try write("inside.bin", 4_000)
        let model = ready()

        model.requestTrash(0)

        XCTAssertNil(model.pendingTrash, "the scan root reached the confirmation")
        XCTAssertNotNil(model.toast, "it was refused without saying why")
    }

    // MARK: - Selecting

    func testTickingSomethingPutsItInThePlan() throws {
        try write("big.bin", 400_000)
        let model = ready()
        let victim = try node(model, "big.bin")

        model.toggleChecked(victim)
        model.requestBulkTrash()

        let plan = try XCTUnwrap(model.reviewPlan)
        XCTAssertEqual(plan.items.map(\.node), [victim])
        XCTAssertNil(model.reviewRefusal)
    }

    func testUntickingTakesItBackOut() throws {
        try write("big.bin", 400_000)
        let model = ready()
        let victim = try node(model, "big.bin")

        model.toggleChecked(victim)
        model.toggleChecked(victim)

        XCTAssertTrue(model.checked.isEmpty)
    }

    /// The total under the list is the total of what is ticked right now, so it
    /// has to follow a tick made while the list is already on screen.
    func testThePlanFollowsATickMadeWhileTheListIsOpen() throws {
        try write("one.bin", 400_000)
        try write("two.bin", 900_000)
        let model = ready()
        let one = try node(model, "one.bin"), two = try node(model, "two.bin")

        model.toggleChecked(one)
        model.requestBulkTrash()
        let before = try XCTUnwrap(model.reviewPlan).bytes

        model.toggleChecked(two)

        let after = try XCTUnwrap(model.reviewPlan).bytes
        XCTAssertGreaterThan(after, before, "the total did not follow the tick that changed it")
        XCTAssertEqual(Set(try XCTUnwrap(model.reviewPlan).items.map(\.node)), [one, two])
    }

    // MARK: - The guards

    /// Ticking every copy in a group would leave nothing behind. The planner
    /// refuses it; refusing the tick is better, because it says so before a
    /// selection has been built that cannot be used.
    func testTheLastCopyCannotBeTicked() throws {
        try write("a/photo.bin", 300_000)
        try write("b/photo.bin", 300_000)
        let model = ready()
        let left = try node(model, "a/photo.bin"), right = try node(model, "b/photo.bin")
        model.matchGroups = [[left, right]]

        model.toggleChecked(left)
        XCTAssertTrue(model.checked.contains(left))

        model.toggleChecked(right)
        XCTAssertFalse(model.checked.contains(right),
                       "both copies ticked leaves the group with nothing in it")
    }

    func testSelectExtrasKeepsTheFirstOne() throws {
        try write("a/photo.bin", 300_000)
        try write("b/photo.bin", 300_000)
        try write("c/photo.bin", 300_000)
        let model = ready()
        let nodes = [try node(model, "a/photo.bin"),
                     try node(model, "b/photo.bin"),
                     try node(model, "c/photo.bin")]
        model.matchGroups = [nodes]

        model.checkExtras(nodes.map { PathRef(id: $0, path: "") })

        XCTAssertFalse(model.checked.contains(nodes[0]), "the first copy is the one that stays")
        XCTAssertEqual(model.checked, Set(nodes.dropFirst()))
    }

    /// The copy report does not filter by the never-touch list, so a folder
    /// excluded in an earlier session can still be offered. It must not tick.
    func testSomethingOnTheNeverTouchListCannotBeTicked() throws {
        try write("keep/photo.bin", 300_000)
        let model = ready()
        let safe = try node(model, "keep")
        model.excludedPaths = [model.tree!.withStore { $0.path(safe) }]

        model.toggleChecked(safe)

        XCTAssertTrue(model.checked.isEmpty, "the never-touch list did not stop the tick")
        XCTAssertTrue(model.isNeverTouch(safe))
    }

    /// A selection made entirely of excluded things produces a review with
    /// nothing in it, and saying so is the difference between "nothing matched"
    /// and a screen that looks broken.
    func testASelectionThatIsEntirelyExcludedIsRefusedNotShownEmpty() throws {
        try write("keep/photo.bin", 300_000)
        let model = ready()
        let safe = try node(model, "keep")
        // Ticked before the exclusion exists, which is the only way in.
        model.toggleChecked(safe)
        model.excludedPaths = [model.tree!.withStore { $0.path(safe) }]

        model.requestBulkTrash()

        XCTAssertNil(model.reviewing, "a review with nothing in it should not stay on screen")
        XCTAssertNotNil(model.toast)
    }

    /// A scan root is not a candidate however it was reached — and the reason
    /// given has to be the real one. The review comes back empty for several
    /// different reasons and cancelling drops the refusal that says which, so
    /// every one of them reported the never-touch list.
    func testTheScanRootIsRefusedAndSaysWhy() throws {
        try write("one.bin", 400_000)
        let model = ready()

        model.toggleChecked(0)
        model.requestBulkTrash()

        XCTAssertNil(model.reviewPlan)
        XCTAssertEqual(model.toast, L10n.shared[.cannotRemoveScanRoot],
                       "told the user about the never-touch list for a scan root")
    }

    // MARK: - Letting go

    func testCancellingDropsThePlanButNotTheSelection() throws {
        try write("big.bin", 400_000)
        let model = ready()
        model.toggleChecked(try node(model, "big.bin"))
        model.requestBulkTrash()
        XCTAssertNotNil(model.reviewPlan)

        model.cancelBulkTrash()

        XCTAssertNil(model.reviewing)
        XCTAssertNil(model.reviewPlan)
        XCTAssertFalse(model.checked.isEmpty, "closing the list is not the same as unticking")
    }
}
