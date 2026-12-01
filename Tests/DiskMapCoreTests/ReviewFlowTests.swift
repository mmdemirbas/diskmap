import DiskMapCore
import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan
@testable import DiskMapReports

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

    // MARK: - Deciding many at once

    /// Three sets of copies across two folders, opened in the review.
    private func reviewingCopies() throws -> AppModel {
        for name in ["a.bin", "b.bin", "c.bin"] {
            let size = 2_000_000 + name.unicodeScalars.first!.value.hashValue % 7 * 1_000
            try write("keep/\(name)", Int(size))
            try write("spare/\(name)", Int(size))
        }
        try write("spare/only-here.bin", 2_500_000)
        let model = ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        model.reviewAllCopies()
        XCTAssertEqual(model.reviewing?.filter(\.isCopyGroup).count, 3)
        return model
    }

    private func ticked(_ model: AppModel) throws -> Set<String> {
        let tree = try XCTUnwrap(model.tree)
        return Set(tree.withStore { store in
            // The last two components: the temporary folder is reached by
            // more than one name, so a prefix cannot be cut off by length.
            model.checked.map { store.path($0).split(separator: "/").suffix(2).joined(separator: "/") }
        })
    }

    /// Ticking a whole list never empties a set of copies: one stays in each.
    func testTickingEverythingStillLeavesOneCopyOfEach() throws {
        let model = try reviewingCopies()
        let all = (model.reviewing ?? []).flatMap { $0.members.map(\.node) }

        model.setChecked(all, going: false)
        XCTAssertTrue(model.checked.isEmpty)
        model.setChecked(all, going: true)

        XCTAssertEqual(model.checked.count, 3, "one of each pair, and no more")
        for group in model.reviewing ?? [] {
            XCTAssertEqual(group.members.filter { !model.checked.contains($0.node) }.count, 1)
        }
        XCTAssertNotNil(model.reviewPlan, "the planner refused what the bulk tick produced")
    }

    /// The decision most people are making: keep what is in this folder.
    func testKeepingAFolderTicksItsCopiesElsewhere() throws {
        let model = try reviewingCopies()
        let groups = model.reviewing ?? []

        model.keepInEachGroup(groups) {
            ($0.path as NSString).deletingLastPathComponent.hasSuffix("/spare")
        }
        XCTAssertEqual(try ticked(model), ["keep/a.bin", "keep/b.bin", "keep/c.bin"])

        model.keepInEachGroup(groups) {
            ($0.path as NSString).deletingLastPathComponent.hasSuffix("/keep")
        }
        XCTAssertEqual(try ticked(model), ["spare/a.bin", "spare/b.bin", "spare/c.bin"])
    }

    /// A rule that matches nothing in a set leaves that set alone.
    func testARuleThatSaysNothingAboutASetLeavesItAlone() throws {
        let model = try reviewingCopies()
        let before = model.checked
        model.keepInEachGroup(model.reviewing ?? []) { _ in false }
        XCTAssertEqual(model.checked, before)
    }

    /// Keep the newest of each: the copy changed last stays, the other goes.
    func testKeepingTheNewestOfEach() throws {
        for name in ["a.bin", "b.bin", "c.bin"] {
            try write("keep/\(name)", 2_000_000 + name.count)
        }
        // Written up front so the scan sees the dates.
        for (index, name) in ["a.bin", "b.bin", "c.bin"].enumerated() {
            let size = 2_000_000 + 1_000 * (index + 1)
            try write("keep/\(name)", size)
            try write("spare/\(name)", size)
            let newer = index == 1 ? "keep" : "spare"
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400 * 30)],
                                 ofItemAtPath: root.appendingPathComponent(
                                    "\(newer == "keep" ? "spare" : "keep")/\(name)").path)
        }
        let model = ready()
        model.open(.duplicates)
        model.refreshSummarySync()
        model.reviewAllCopies()

        model.keepByDate(model.reviewing ?? [], newest: true)
        XCTAssertEqual(try ticked(model), ["keep/a.bin", "spare/b.bin", "keep/c.bin"])

        model.keepByDate(model.reviewing ?? [], newest: false)
        XCTAssertEqual(try ticked(model), ["spare/a.bin", "keep/b.bin", "spare/c.bin"])
    }

    /// Reviewing a cleanup suggestion keeps the user on the tool they asked from.
    func testReviewingASuggestionDoesNotSwitchTools() throws {
        let model = try reviewingCopies()
        model.cancelBulkTrash()
        model.openTool(.space)
        XCTAssertEqual(model.activeTab, .space)
        let tree = try XCTUnwrap(model.tree)
        model.space.loadSynchronously(tree: tree, root: 0, cache: SignatureCache())
        if let suggestion = model.suggestions.first(where: { !$0.nodes.isEmpty }) {
            model.review(suggestion)
            XCTAssertEqual(model.activeTab, .space)
        }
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

    /// The list on screen said what each item was. A file rewritten while it
    /// is up keeps its node — a relist updates a row in place when only its
    /// size and date move — so the fresh plan named the same nodes and the
    /// executor described each target from the tree as it is now. The check
    /// against the disk then agreed with itself, and a file that was no
    /// longer the one approved went to the Trash.
    func testAFileRewrittenWhileTheListIsUpIsNotTrashed() throws {
        try write("draft.bin", 400_000)
        let model = ready()
        let victim = try node(model, "draft.bin")
        model.toggleChecked(victim)
        model.requestBulkTrash()
        XCTAssertNotNil(model.reviewPlan)

        // Rewritten at another size and date, and the live tree hears of it.
        let url = root.appendingPathComponent("draft.bin")
        try Data(repeating: 3, count: 2_400_000).write(to: url)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: url.path)
        try XCTUnwrap(model.tree).refresh(directory: root.path)
        XCTAssertEqual(try node(model, "draft.bin"), victim, "the fixture no longer keeps the node")

        model.confirmBulkTrash()
        for batch in model.undoStack {
            for item in batch.items { if let at = item.trashURL { try? fm.removeItem(at: at) } }
        }
        XCTAssertTrue(fm.fileExists(atPath: url.path),
                      "a file rewritten after the list was shown went to the Trash")
    }

    /// A folder and a file inside it, both ticked: the plan takes the folder
    /// and the file goes with it. Only the folder's own tick was cleared, so
    /// the file's stayed, and the count under the list went on announcing
    /// bytes that were already in the Trash.
    func testTicksInsideATrashedFolderGoWithIt() throws {
        try write("old/inside.bin", 400_000)
        try write("old/other.bin", 100_000)
        let model = ready()
        model.toggleChecked(try node(model, "old"))
        model.toggleChecked(try node(model, "old/inside.bin"))
        model.requestBulkTrash()
        XCTAssertEqual(model.reviewPlan?.items.count, 1)

        model.confirmBulkTrash()
        for batch in model.undoStack {
            for item in batch.items { if let at = item.trashURL { try? fm.removeItem(at: at) } }
        }
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("old").path))
        XCTAssertEqual(model.checked, [], "a tick inside the trashed folder stayed")
        XCTAssertEqual(model.checkedBytes, 0)
    }

    /// A folder removed outside the app reaches the tree as the folder's own
    /// `.removed` flag; what was inside keeps its row, unflagged. The tick
    /// retention after a report reload asked only for the node's own flag, so
    /// a tick on a file inside the removed folder survived and the count under
    /// the list went on announcing bytes that were no longer on the disk.
    func testATickInsideAFolderRemovedElsewhereIsDroppedOnTheNextReload() throws {
        try write("old/inside.bin", 400_000)
        try write("kept.bin", 100_000)
        let model = ready()
        model.open(.duplicates)
        let inside = try node(model, "old/inside.bin")
        let kept = try node(model, "kept.bin")
        model.toggleChecked(inside)
        model.toggleChecked(kept)
        XCTAssertEqual(model.checked, [inside, kept])

        let tree = try XCTUnwrap(model.tree)
        tree.markRemoved(try node(model, "old"))
        XCTAssertTrue(tree.withStore { $0.isGone(inside) })
        model.refreshSummarySync()
        XCTAssertEqual(model.checked, [kept], "a tick inside a removed folder survived the reload")
    }

    /// The same rule in the map: a folder being looked at that went with a
    /// removed parent is climbed out of, and a selection inside it is let go,
    /// rather than the screen listing and describing what is no longer there.
    func testTheMapClimbsOutOfAFolderInsideARemovedOne() throws {
        try write("old/sub/inside.bin", 400_000)
        try write("kept.bin", 100_000)
        let model = ready()
        let sub = try node(model, "old/sub")
        model.enter(sub)
        model.select(try node(model, "old/sub/inside.bin"))
        XCTAssertNotNil(model.map.selectedInfo)

        try XCTUnwrap(model.tree).markRemoved(try node(model, "old"))
        model.rebuild()
        XCTAssertEqual(model.currentDirectory, 0, "the map stayed in a folder inside a removed one")
        XCTAssertNil(model.map.selectedInfo, "the selection inside a removed folder was still described")
    }

    /// The list persists, and under `swift test` it persists in the test
    /// runner's own defaults domain, not the app's. Whatever was there is put
    /// back, and the model starts each test with an empty list.
    private func keepingTheStoredList(_ model: AppModel) -> () -> Void {
        let key = AppModel.exclusionsKey
        let stored = UserDefaults.standard.object(forKey: key)
        model.excludedPaths = []
        return {
            if let stored { UserDefaults.standard.set(stored, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    /// Trashing a folder takes what is inside it, so the planner drops a
    /// folder holding a never-touch path. The tick asked only "is this inside
    /// the list", so the parent ticked, the count announced its bytes, and the
    /// plan then dropped it — two screens answering the same question by two
    /// rules. The tick now refuses it, says why, and agrees with the planner.
    func testTheParentOfANeverTouchFolderCannotBeTicked() throws {
        try write("projects/keep-out/notes.txt", 40_000)
        try write("projects/old.bin", 40_000)
        let model = ready()
        let restore = keepingTheStoredList(model)
        defer { restore() }
        // The spelling a panel would hand over for the temporary folder,
        // which the tree holds resolved.
        model.exclude(root.appendingPathComponent("projects/keep-out").path)

        let projects = try node(model, "projects")
        let state = model.tickState(projects)
        XCTAssertFalse(state.ticked)
        XCTAssertEqual(state.refusal, L10n.shared[.refuseHoldsExcluded],
                       "the folder holding a never-touch path could be ticked")
        model.toggleChecked(projects)
        XCTAssertEqual(model.checked, [])

        // The folder on the list itself keeps its own reason.
        XCTAssertEqual(model.tickState(try node(model, "projects/keep-out")).refusal,
                       L10n.shared[.refuseExcluded])
        // A sibling outside it is untouched by either rule.
        XCTAssertNil(model.tickState(try node(model, "projects/old.bin")).refusal)

        // And the planner answers the same for every row the screen offered.
        let tree = try XCTUnwrap(model.tree)
        for path in ["projects", "projects/keep-out", "projects/keep-out/notes.txt",
                     "projects/old.bin"] {
            let id = try node(model, path)
            let dropped = tree.withStore { store -> Bool in
                guard case .success(let plan) = TrashPlanner.plan(
                    store: store, selected: [id], excluded: model.excludedPaths,
                    volumeWithoutTrash: { _ in nil }) else { return false }
                return plan.excluded == 1
            }
            XCTAssertEqual(dropped, model.isNeverTouch(id), "the tick and the planner disagree on \(path)")
        }
    }

    /// Adding a folder to the list unticks what it covers, and a ticked parent
    /// too: the planner would drop it.
    func testAddingAFolderToTheListUnticksItsTickedParent() throws {
        try write("projects/keep-out/notes.txt", 40_000)
        let model = ready()
        let restore = keepingTheStoredList(model)
        defer { restore() }
        let projects = try node(model, "projects")
        model.toggleChecked(projects)
        XCTAssertEqual(model.checked, [projects])
        model.exclude(root.appendingPathComponent("projects/keep-out").path)
        XCTAssertEqual(model.checked, [], "a ticked parent of a never-touch folder stayed ticked")
    }

    /// The same through the one-item sheet.
    func testAFileRewrittenWhileTheSheetIsUpIsNotTrashed() throws {
        try write("draft.bin", 400_000)
        let model = ready()
        model.requestTrash(try node(model, "draft.bin"))
        XCTAssertNotNil(model.pendingTrash)

        let url = root.appendingPathComponent("draft.bin")
        try Data(repeating: 3, count: 2_400_000).write(to: url)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: url.path)
        try XCTUnwrap(model.tree).refresh(directory: root.path)

        model.confirmPendingTrash()
        for batch in model.undoStack {
            for item in batch.items { if let at = item.trashURL { try? fm.removeItem(at: at) } }
        }
        XCTAssertTrue(fm.fileExists(atPath: url.path),
                      "a file rewritten after the sheet was shown went to the Trash")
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

    // MARK: - One list, whichever screen ticked it

    /// A file ticked in the files table is not a copy of anything, so no
    /// report has to vouch for it. A report reloading used to drop it.
    func testAPlainTickOutlivesAReportReload() throws {
        try write("big.bin", 400_000)
        try write("other.bin", 300_000)
        let model = ready()
        let victim = try node(model, "big.bin")
        model.open(.duplicates)

        model.toggleChecked(victim)
        model.refreshSummarySync()

        XCTAssertEqual(model.checked, [victim])
    }

    /// A tick made on a copy is only good while the set it belonged to
    /// stands. With the set gone, what was an extra may be the only one left.
    func testACopyTickGoesWhenItsSetDoes() throws {
        try write("a/photo.bin", 300_000)
        try write("b/other.bin", 310_000)
        let model = ready()
        let left = try node(model, "a/photo.bin"), right = try node(model, "b/other.bin")
        model.open(.duplicates)
        // Listed as copies by the last report, and not by the next one.
        model.matchGroups = [[left, right]]
        model.toggleChecked(left)

        model.refreshSummarySync()

        XCTAssertTrue(model.checked.isEmpty, "a tick outlived the set that vouched for it")
    }

    /// Opening a suggestion for a look replaced whatever had been ticked by
    /// hand. The hand-made ticks are set aside and come back.
    func testASuggestionGivesBackTheTicksItSetAside() throws {
        try write("mine.bin", 400_000)
        try write("cache/blob.bin", 500_000)
        let model = ready()
        let mine = try node(model, "mine.bin"), blob = try node(model, "cache/blob.bin")
        model.toggleChecked(mine)

        model.review(CleanupSuggestion(kind: .appCaches, safety: .comesBack, bytes: 500_000,
                                       nodes: [blob], itemCount: 1))
        XCTAssertEqual(model.checked, [blob], "the review is of the suggestion alone")
        XCTAssertEqual(try XCTUnwrap(model.reviewPlan).items.map(\.node), [blob])

        model.cancelBulkTrash()

        XCTAssertEqual(model.checked, [mine])
    }

    /// The ticks set aside name nodes of the tree they were made in.
    func testTicksSetAsideDoNotSurviveANewTree() throws {
        try write("mine.bin", 400_000)
        try write("cache/blob.bin", 500_000)
        let model = ready()
        model.toggleChecked(try node(model, "mine.bin"))
        model.review(CleanupSuggestion(kind: .appCaches, safety: .comesBack, bytes: 500_000,
                                       nodes: [try node(model, "cache/blob.bin")], itemCount: 1))

        model.adopt(LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: root.path))))
        model.cancelBulkTrash()

        XCTAssertTrue(model.checked.isEmpty, "a tick from the previous tree came back into this one")
    }

    // MARK: - What the copies come to

    /// Two folders that match whole, and a subfolder of each that also matches
    /// a third somewhere else: two rows, sharing bytes. The total counts what
    /// would go once.
    func testReclaimableDoesNotCountNestedMatchesTwice() throws {
        for side in ["a", "b"] {
            try write("\(side)/set/one.bin", 600_000)
            try write("\(side)/set/two.bin", 700_000)
            try write("\(side)/extra.bin", 900_000)
        }
        try write("c/set/one.bin", 600_000)
        try write("c/set/two.bin", 700_000)
        try write("c/unrelated.bin", 1_100_000)
        let model = ready()

        let (rows, total, expected) = try XCTUnwrap(model.tree).withStore { store -> (Int64, Int64, Int64) in
            let folders = FolderMatches.find(store: store, root: 0, minimumSize: 100_000)
            let files = Duplicates.find(store: store, root: 0, minimumSize: 100_000,
                                        insideMatched: folders)
            let b = store.find(path: self.root.appendingPathComponent("b").path)!
            let cSet = store.find(path: self.root.appendingPathComponent("c/set").path)!
            return (folders.reduce(0) { $0 + $1.reclaimable } + files.reduce(0) { $0 + $1.reclaimable },
                    Duplicates.reclaimable(store: store, folders: folders, files: files),
                    store.totalPhysical[Int(b)] + store.totalPhysical[Int(cSet)])
        }

        XCTAssertGreaterThan(rows, total, "the fixture has no nested match, so this proves nothing")
        XCTAssertEqual(total, expected, "one whole copy of the pair and the third copy of the set")
    }

    // MARK: - A content check's fingerprint

    /// A copy inside a folder that has gone to the Trash is gone too, though
    /// only the folder carries the mark. The fingerprint a content check is
    /// kept by counted it as still there.
    func testAFileInsideARemovedFolderChangesTheFingerprint() throws {
        try write("box/copy.bin", 300_000)
        let model = ready()
        let tree = try XCTUnwrap(model.tree)
        let file = try node(model, "box/copy.bin"), box = try node(model, "box")
        let before = tree.withStore { ReportsModule.fingerprint($0, [file]) }

        tree.markRemoved(box)

        let after = tree.withStore { ReportsModule.fingerprint($0, [file]) }
        XCTAssertNotEqual(before, after, "a file whose folder went to the Trash still counted as unchanged")
    }
}

