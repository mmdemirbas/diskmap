import AppKit
import DiskMapCore
import SwiftUI
import XCTest
@testable import DiskMapApp

/// The comparison from the app's side: pick two folders, look at the
/// difference, read the plan, carry it out.
///
/// The core has its own tests for what a plan contains. This one exists because
/// the app layer hops between actors three times on the way — the walk, the
/// plan, the run — and a screen that never leaves "reading both folders…" is a
/// bug no core test can see.
@MainActor
final class CompareFlowTests: XCTestCase {
    private var root: URL!
    private var left: URL!
    private var right: URL!
    private let fm = FileManager.default
    private var trashed: [URL] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmflow-\(UUID().uuidString)")
        left = root.appendingPathComponent("left")
        right = root.appendingPathComponent("right")
        try fm.createDirectory(at: left, withIntermediateDirectories: true)
        try fm.createDirectory(at: right, withIntermediateDirectories: true)
        left = URL(fileURLWithPath: canonicalPath(left.path) ?? left.path)
        right = URL(fileURLWithPath: canonicalPath(right.path) ?? right.path)
    }

    override func tearDownWithError() throws {
        for url in trashed { try? fm.removeItem(at: url) }
        trashed = []
        if let root { try? fm.removeItem(at: root) }
    }

    private func write(_ base: URL, _ relative: String, bytes: Int,
                       modified: Date? = nil) throws {
        let url = base.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
        if let modified {
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    /// The model does its work on detached tasks, so a test has to wait for the
    /// state rather than for a call to return.
    private func waitFor(_ what: String, _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// What is on screen, as paths, which is what the assertions are about.
    private func paths(_ m: AppModel) -> [String] {
        guard let tree = m.folderComparison?.tree else { return [] }
        return m.compareRows.map { tree.relativePath($0) }
    }

    private func model() -> AppModel {
        let m = AppModel()
        m.compareLeft = left.path
        m.compareRight = right.path
        return m
    }

    func testTheWholeWayThroughFromPickingToWriting() async throws {
        try write(left, "keep.bin", bytes: 400)
        try write(right, "keep.bin", bytes: 400)
        try write(left, "new/deep.bin", bytes: 900)
        try write(right, "stale.bin", bytes: 700)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }

        let comparison = try XCTUnwrap(m.folderComparison)
        XCTAssertEqual(comparison.summary.onlyLeft, 2, "the folder and the file inside it")
        XCTAssertEqual(comparison.summary.onlyRight, 1)
        XCTAssertFalse(m.compareRows.isEmpty, "the list would be empty on screen")

        m.syncDirection = .mirrorLeftToRight
        m.previewSync()
        XCTAssertEqual(m.comparePage, .plan)
        let plan = try XCTUnwrap(m.syncPlan)
        XCTAssertEqual(plan.steps.count, 2)

        m.runSync()
        XCTAssertEqual(m.comparePage, .result)
        try await waitFor("the sync") { m.syncOutcome != nil }
        let outcome = try XCTUnwrap(m.syncOutcome)
        trashed += outcome.trashed.compactMap(\.trashURL)
        XCTAssertTrue(outcome.succeeded, "\(outcome.failures)")

        XCTAssertTrue(fm.fileExists(atPath: right.path + "/new/deep.bin"))
        XCTAssertFalse(fm.fileExists(atPath: right.path + "/stale.bin"))

        // And the screen no longer claims the old difference, because the
        // folders it described no longer exist in that shape.
        XCTAssertNil(m.folderComparison)
    }

    /// The tools are tabs, so the copies list's "Compare" button and the map's
    /// compare button stay in reach while a sync writes. Pressing one used to
    /// cancel the sync through the token slot the two shared, move the page off
    /// the progress, and let the sync's completion clear whatever comparison
    /// had been started meanwhile. A sync is stopped by its own Cancel or by
    /// closing the tool, and nothing else.
    func testAComparisonAskedForMidSyncDoesNotStopTheSync() async throws {
        let count = 300
        for i in 0..<count { try write(left, "f\(i).bin", bytes: 2000) }

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        m.syncDirection = .mirrorLeftToRight
        m.previewSync()
        XCTAssertEqual(try XCTUnwrap(m.syncPlan).steps.count, count)

        m.runSync()
        XCTAssertTrue(m.syncRunning)
        m.openCompare(left: left.path, right: right.path)
        m.runComparison()
        XCTAssertEqual(m.comparePage, .result, "the progress and its Cancel stay on screen")
        XCTAssertFalse(m.comparing, "nothing reads the folders while they are being written")

        try await waitFor("the sync") { m.syncOutcome != nil }
        let outcome = try XCTUnwrap(m.syncOutcome)
        trashed += outcome.trashed.compactMap(\.trashURL)
        XCTAssertFalse(outcome.cancelled, "the sync was stopped by a comparison nobody asked to stop it")
        XCTAssertEqual(outcome.completed, count)
        XCTAssertNil(m.folderComparison)
    }

    /// Closing the tool still stops a sync, as it did when the two shared one
    /// token.
    func testClosingTheToolStillStopsASync() async throws {
        for i in 0..<300 { try write(left, "f\(i).bin", bytes: 2000) }
        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        m.previewSync()
        m.runSync()
        m.closeCompare()
        try await waitFor("the sync") { m.syncOutcome != nil }
        let outcome = try XCTUnwrap(m.syncOutcome)
        trashed += outcome.trashed.compactMap(\.trashURL)
        XCTAssertTrue(outcome.cancelled)
    }

    /// Changing a filter must not go back to the disk: the comparison is
    /// already in hand, and re-walking it would be seconds of nothing on a
    /// screen that was showing an answer a moment ago.
    func testFilteringJustRebuildsTheRows() async throws {
        for base in [left!, right!] { try write(base, "same.bin", bytes: 100) }
        try write(left, "extra.bin", bytes: 50)
        try write(right, "theirs.bin", bytes: 70)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        let held = m.folderComparison

        XCTAssertEqual(m.compareRows.count, 2, "differences, which is the default")

        for (filter, expected) in [(CompareFilter.all, 3), (.identical, 1),
                                   (.onlyLeft, 1), (.onlyRight, 1), (.differs, 0)] {
            m.compareFilter = filter
            m.rebuildCompareRows()
            XCTAssertEqual(m.compareRows.count, expected, "\(filter)")
            XCTAssertEqual(m.compareRowsOmitted, 0)
        }
        m.compareFilter = .differences
        XCTAssertNotNil(m.folderComparison, "filtering re-walked the disk")
        XCTAssertEqual(m.folderComparison?.entries.count, held?.entries.count)
    }

    /// The other axis, and the reason it is its own control: two files can hold
    /// the same bytes and still have been written at different times.
    func testTheDateFilterIsIndependentOfTheKind() async throws {
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        let recent = Date(timeIntervalSince1970: 1_700_000_000)
        try write(left, "same-but-newer.bin", bytes: 100, modified: recent)
        try write(right, "same-but-newer.bin", bytes: 100, modified: old)
        try write(left, "untouched.bin", bytes: 200, modified: old)
        try write(right, "untouched.bin", bytes: 200, modified: old)
        try write(left, "mine.bin", bytes: 300, modified: recent)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }

        m.compareFilter = .all
        m.dateFilter = .leftNewer
        m.rebuildCompareRows()
        XCTAssertEqual(paths(m), ["same-but-newer.bin"],
                       "matched by content, still newer on the left")

        m.dateFilter = .sameDate
        m.rebuildCompareRows()
        XCTAssertEqual(paths(m), ["untouched.bin"])

        // Something present on one side only has no second date to beat, so
        // every date filter but "any" leaves it out.
        m.dateFilter = .rightNewer
        m.rebuildCompareRows()
        XCTAssertTrue(m.compareRows.isEmpty, "\(paths(m))")

        m.dateFilter = .any
        m.compareFilter = .onlyLeft
        m.rebuildCompareRows()
        XCTAssertEqual(paths(m), ["mine.bin"])
    }

    /// Biggest first within each folder, because that is the order in which
    /// the decisions inside it are worth making. Across folders the tree's own
    /// order wins, which is what makes it a tree.
    func testRowsAreBiggestFirst() async throws {
        try write(left, "small.bin", bytes: 1_000)
        try write(left, "large.bin", bytes: 900_000)
        try write(left, "middle.bin", bytes: 60_000)
        try write(right, "placeholder.bin", bytes: 10)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        XCTAssertGreaterThan(m.compareRows.count, 3, "not enough rows to be a test")
        let tree = try XCTUnwrap(m.folderComparison?.tree)
        let sizes = m.compareRows.map { max(tree.bytes($0, on: .left), tree.bytes($0, on: .right)) }
        XCTAssertEqual(sizes, sizes.sorted(by: >))
    }

    func testARefusalReachesTheScreenRatherThanAnEmptyList() async throws {
        let m = AppModel()
        m.compareLeft = left.path
        m.compareRight = left.path
        m.runComparison()
        try await waitFor("the refusal") { m.compareRefusal != nil }
        XCTAssertEqual(m.compareRefusal, .sameFolder(left.path))
        XCTAssertNil(m.folderComparison)
    }

    // MARK: - Choosing what goes in the plan

    /// Ticking a folder takes everything it stands for with it. That is the
    /// only reading that makes sense — the row *is* the decision — and it is
    /// what keeps a folder with a hundred thousand files inside it to one
    /// click.
    func testUntickingAFolderTakesEverythingItStandsFor() async throws {
        for i in 0..<4 { try write(left, "Photos/one-\(i).jpg", bytes: 500 + i) }
        try write(right, "Photos/theirs.jpg", bytes: 700)
        try write(left, "loose.txt", bytes: 30)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        let tree = try XCTUnwrap(m.folderComparison?.tree)
        let total = try XCTUnwrap(m.folderComparison?.entries.count)
        XCTAssertEqual(m.compareIncludedCount, total, "everything starts in")

        let photos = try XCTUnwrap(m.compareRows.first { tree.name($0) == "Photos" })
        XCTAssertEqual(m.compareInclusion(tree, photos), .all)
        m.toggleCompareInclusion(tree, photos)
        XCTAssertEqual(m.compareInclusion(tree, photos), .none)
        XCTAssertEqual(m.compareIncludedCount, 1, "only the loose file is left in")

        // And a single file inside it comes back on its own, which leaves the
        // folder partly in.
        let one = try XCTUnwrap(tree.children(of: photos).first)
        m.toggleCompareInclusion(tree, one)
        XCTAssertEqual(m.compareInclusion(tree, photos), .some)
        XCTAssertEqual(m.compareIncludedCount, 2)
    }

    /// A row the comparison never walked into belongs to the decision made
    /// above it, so unticking it unticks that whole decision rather than
    /// silently doing nothing.
    func testARowInsideACollapsedDecisionTicksThatDecision() async throws {
        for i in 0..<6 { try write(left, "archive/f\(i).bin", bytes: 100 + i) }

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        let tree = try XCTUnwrap(m.folderComparison?.tree)

        let archive = try XCTUnwrap(m.compareRows.first)
        m.toggleCompareExpanded(archive)
        let inside = try XCTUnwrap(m.compareRows.dropFirst().first)

        m.toggleCompareInclusion(tree, inside)
        XCTAssertEqual(m.compareIncludedCount, 0)
        XCTAssertEqual(m.compareInclusion(tree, archive), .none,
                       "the folder is the decision, and it is out")
    }

    func testWhatIsTickedIsWhatThePlanDoes() async throws {
        try write(left, "one.txt", bytes: 10)
        try write(left, "two.txt", bytes: 20)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        let tree = try XCTUnwrap(m.folderComparison?.tree)

        let two = try XCTUnwrap(m.compareRows.first { tree.name($0) == "two.txt" })
        m.toggleCompareInclusion(tree, two)
        m.syncDirection = .mirrorLeftToRight
        m.previewSync()

        let plan = try XCTUnwrap(m.syncPlan)
        XCTAssertEqual(plan.steps.map(\.relativePath), ["one.txt"])
        XCTAssertEqual(plan.skipped, 1)

        m.includeNoDecision()
        m.previewSync()
        XCTAssertNil(m.syncPlan, "nothing ticked is nothing to do")
        XCTAssertEqual(m.compareRefusal, .nothingToDo)
    }

    /// The reason the whole space-freeing direction is safe to offer: what the
    /// deep check found to differ is never removed, whatever the plan says.
    func testFreeingSpaceRespectsTheContentCheck() async throws {
        try write(left, "twin.bin", bytes: 64)
        try write(right, "twin.bin", bytes: 64)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }

        m.verifyComparison()
        try await waitFor("the content check") { m.compareVerification != nil }
        m.syncDirection = .removeLeftDuplicates
        m.previewSync()

        let plan = try XCTUnwrap(m.syncPlan)
        XCTAssertTrue(plan.contentWasChecked, "the plan must say the bytes were read")
        XCTAssertEqual(plan.steps.map(\.relativePath), ["twin.bin"])
    }

    /// A content check is about the comparison it was started on. Starting a
    /// new comparison while one ran — swapping the sides, picking another
    /// folder — let the old check land afterwards and stand as the new
    /// comparison's check, which is what removing a side is gated on. It also
    /// cleared the new walk's cancel token, so Stop no longer stopped it.
    func testAContentCheckDoesNotOutliveItsComparison() async throws {
        try write(left, "twin.bin", bytes: 64)
        try write(right, "twin.bin", bytes: 64)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }

        m.verifyComparison()
        m.swapCompareSides()
        try await waitFor("the new comparison") { m.folderComparison != nil && !m.comparing }
        try await waitFor("the old check to wind down") { !m.compareVerifying }
        // One more turn of the main actor for anything still queued.
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNil(m.compareVerification,
                     "a check made on the previous comparison stands as this one's")
    }

    // MARK: - The screen itself

    /// Every page draws at the same size — the outer frame sees to that — and
    /// each one draws something of its own.
    func testEveryPageDrawsItsOwnContent() async throws {
        try write(left, "a-long-enough-name-to-see.bin", bytes: 400_000)
        try write(right, "b-another-visible-name.bin", bytes: 500_000)

        let m = model()
        m.renderMode = true
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }

        m.comparePage = .diff
        let diff = try XCTUnwrap(render(CompareView(model: m)), "the difference page drew nothing")
        m.previewSync()
        m.comparePage = .plan
        let plan = try XCTUnwrap(render(CompareView(model: m)), "the plan page drew nothing")
        m.comparePage = .result
        let result = try XCTUnwrap(render(CompareView(model: m)), "the result page drew nothing")

        let sizes = [diff.size, plan.size, result.size]
        XCTAssertEqual(Set(sizes.map(\.height)).count, 1, "\(sizes)")
        XCTAssertEqual(Set(sizes.map(\.width)).count, 1, "\(sizes)")
        XCTAssertNotEqual(diff.data, plan.data, "two pages, one drawing")
        XCTAssertNotEqual(plan.data, result.data, "two pages, one drawing")
    }

    /// The list, drawn on its own.
    ///
    /// Asked of the whole sheet this question cannot be answered: the header
    /// above the list draws either way, so a list that renders nothing still
    /// changes the picture. Two different row sets must produce two different
    /// pictures, which a list drawing nothing cannot do.
    func testTheRowsThemselvesReachThePageOffscreen() async throws {
        for i in 0..<12 { try write(left, "difference-\(i).bin", bytes: 10_000 + i * 97) }
        try write(right, "theirs.bin", bytes: 5_000)

        let m = model()
        m.renderMode = true
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        XCTAssertGreaterThan(m.compareRows.count, 6, "not enough rows to be a test")
        let wide = try XCTUnwrap(render(DiffRowList(model: m)), "the list drew nothing")

        // The same tree, filtered down to the one thing only the right has.
        m.compareFilter = .onlyRight
        m.rebuildCompareRows()
        XCTAssertEqual(m.compareRows.count, 1)
        let narrow = try XCTUnwrap(render(DiffRowList(model: m)), "the list drew nothing")

        XCTAssertNotEqual(wide.data, narrow.data,
                          "twelve rows and one row drew the same picture, so the rows are not there")
    }

    /// Opening a folder the comparison stopped at is the whole point of the
    /// tree: a hundred-thousand-file match costs one row until it is clicked,
    /// and then it costs what is inside it.
    func testOpeningAFolderTheComparisonStoppedAtShowsItsContents() async throws {
        for i in 0..<8 { try write(left, "archive/file-\(i).bin", bytes: 1_000 + i) }
        try write(left, "loose.bin", bytes: 50)
        try write(right, "loose.bin", bytes: 50)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        let tree = try XCTUnwrap(m.folderComparison?.tree)

        XCTAssertEqual(paths(m), ["archive"], "one row for the whole folder")
        let folder = try XCTUnwrap(m.compareRows.first)
        XCTAssertTrue(tree.isExpandable(folder))
        XCTAssertFalse(tree.isOpen(folder), "it should not have been walked into")

        m.toggleCompareExpanded(folder)
        XCTAssertEqual(m.compareRows.count, 9, "the folder and its eight files")
        XCTAssertEqual(Set(paths(m).dropFirst()),
                       Set((0..<8).map { "archive/file-\($0).bin" }))
        for id in m.compareRows.dropFirst() {
            XCTAssertEqual(tree.kind(id), .onlyLeft, "everything inside is one-sided too")
        }

        m.toggleCompareExpanded(folder)
        XCTAssertEqual(paths(m), ["archive"], "and it shuts again")
    }

    /// Opening a matching folder must not turn it into a difference: the rows
    /// underneath are all `identical`, so the default filter hides them and the
    /// folder shuts back to a single row.
    func testOpeningAMatchingFolderShowsMatchesRatherThanDifferences() async throws {
        for base in [left!, right!] {
            for i in 0..<6 { try write(base, "same/file-\(i).bin", bytes: 2_000 + i) }
        }
        try write(left, "extra.bin", bytes: 40)

        let m = model()
        m.runComparison()
        try await waitFor("the comparison") { m.folderComparison != nil }
        let tree = try XCTUnwrap(m.folderComparison?.tree)
        XCTAssertEqual(paths(m), ["extra.bin"], "a matching folder is not a difference")

        m.compareFilter = .all
        m.rebuildCompareRows()
        let folder = try XCTUnwrap(m.compareRows.first { tree.name($0) == "same" })
        m.toggleCompareExpanded(folder)
        XCTAssertEqual(m.compareRows.count, 8, "the folder, its six files and the extra")

        // Back to differences: the folder is open, everything under it matches,
        // so the open folder is dropped rather than left as a row leading
        // nowhere.
        m.compareFilter = .differences
        m.rebuildCompareRows()
        XCTAssertEqual(paths(m), ["extra.bin"])
    }

    private func render<V: View>(_ view: V) -> (data: Data, size: CGSize)? {
        let renderer = ImageRenderer(content: view.frame(width: 900, height: 660))
        renderer.scale = 1
        guard let cg = renderer.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, CGSize(width: cg.width, height: cg.height))
    }
}
