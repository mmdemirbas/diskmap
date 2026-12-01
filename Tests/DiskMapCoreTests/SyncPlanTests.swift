import DiskMapCore
import XCTest

/// What a mirror or a merge would do, and what it refuses to do.
///
/// The refusals carry most of the weight here. A folder comparison is a
/// pleasant screen to read; the moment it can write, every rule that keeps it
/// from removing the only copy of something has to hold, and holding is
/// something a test can show and a careful reading cannot.
final class SyncPlanTests: XCTestCase {
    private var root: URL!
    private var left: URL!
    private var right: URL!
    private let fm = FileManager.default
    /// Everything this suite put in the Trash, emptied again in teardown so a
    /// test run does not leave litter in the user's Trash.
    private var trashed: [URL] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmsync-\(UUID().uuidString)")
        left = root.appendingPathComponent("left")
        right = root.appendingPathComponent("right")
        try fm.createDirectory(at: left, withIntermediateDirectories: true)
        try fm.createDirectory(at: right, withIntermediateDirectories: true)
        // Everything downstream works in resolved paths — /var is a symlink to
        // /private/var — so the fixtures do too, or every path assertion below
        // compares two spellings of the same folder.
        left = URL(fileURLWithPath: canonicalPath(left.path) ?? left.path)
        right = URL(fileURLWithPath: canonicalPath(right.path) ?? right.path)
    }

    override func tearDownWithError() throws {
        for url in trashed { try? fm.removeItem(at: url) }
        trashed = []
        if let root { try? fm.removeItem(at: root) }
    }

    // MARK: - Fixtures

    @discardableResult
    private func write(_ base: URL, _ relative: String, bytes: Int,
                       fill: UInt8 = 0, modified: Date? = nil) throws -> URL {
        let url = base.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try Data(repeating: fill, count: bytes).write(to: url)
        if let modified {
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    private func compare() throws -> FolderComparison {
        switch FolderDiff.compare(left: left.path, right: right.path) {
        case .success(let c): return c
        case .failure(let f): XCTFail("comparison refused: \(f)"); throw f
        }
    }

    private func plan(_ direction: SyncDirection, excluded: [String] = [],
                      syncRoots: SyncRoots = SyncRoots(roots: [])) throws -> SyncPlan {
        switch SyncPlanner.plan(try compare(), direction: direction,
                                syncRoots: syncRoots, excluded: excluded) {
        case .success(let p): return p
        case .failure(let f): XCTFail("plan refused: \(f)"); throw f
        }
    }

    private func refusal(_ direction: SyncDirection, excluded: [String] = []) throws -> CompareRefusal? {
        switch SyncPlanner.plan(try compare(), direction: direction, excluded: excluded) {
        case .success: return nil
        case .failure(let f): return f
        }
    }

    private func run(_ plan: SyncPlan) -> SyncOutcome {
        let outcome = SyncRunner.run(plan)
        trashed += outcome.trashed.compactMap(\.trashURL)
        return outcome
    }

    private func tree(_ base: URL) throws -> [String: Int] {
        var out: [String: Int] = [:]
        guard let walker = fm.enumerator(at: base, includingPropertiesForKeys: [.fileSizeKey])
        else { return out }
        let prefix = (canonicalPath(base.path) ?? base.path).count + 1
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            out[String(url.path.dropFirst(prefix))] =
                values.isDirectory == true ? -1 : (values.fileSize ?? 0)
        }
        return out
    }

    // MARK: - What a plan contains

    func testAMirrorCopiesReplacesAndRemoves() throws {
        try write(left, "keep.txt", bytes: 10)
        try write(right, "keep.txt", bytes: 10)
        try write(left, "new.txt", bytes: 20)
        try write(left, "changed.txt", bytes: 30)
        try write(right, "changed.txt", bytes: 31)
        try write(right, "stale.txt", bytes: 40)

        let plan = try plan(.mirrorLeftToRight)
        let byPath = Dictionary(uniqueKeysWithValues: plan.steps.map { ($0.relativePath, $0) })

        XCTAssertEqual(byPath["new.txt"]?.action, .copy)
        XCTAssertEqual(byPath["changed.txt"]?.action, .replace)
        XCTAssertEqual(byPath["stale.txt"]?.action, .remove)
        XCTAssertNil(byPath["keep.txt"], "an identical item is not a step")

        // Everything is written into the right-hand folder, and nothing else.
        for step in plan.steps {
            XCTAssertTrue(step.target.isInside(RawPath(right.path)), step.target.display)
        }
        // Figures are on-disk bytes, so they are block-rounded rather than the
        // lengths written above; what matters is which items they add up over.
        let copy = try XCTUnwrap(byPath["new.txt"])
        let replace = try XCTUnwrap(byPath["changed.txt"])
        let remove = try XCTUnwrap(byPath["stale.txt"])
        XCTAssertEqual(plan.bytesToWrite, copy.bytes + replace.bytes)
        XCTAssertEqual(plan.bytesToTrash, replace.replacedBytes + remove.bytes,
                       "the version being replaced goes to the Trash too")
        XCTAssertGreaterThan(replace.replacedBytes, 0)
    }

    /// The runner's every call — copy, trash, rename, the drift check — now
    /// takes the path as bytes. Names outside ASCII are the ordinary case that
    /// exercises that road end to end on a volume that allows them; the names
    /// it exists for cannot be created here and are covered where the bytes
    /// can be injected, in `RawPathTests`.
    func testAMirrorWorksOnNamesOutsideASCII() throws {
        let fresh = "ölçüm 🎞/rapor–2026.txt"
        let changed = "Çağrı/özet.txt"
        let stale = "eski/dosya ✓.txt"
        try write(left, fresh, bytes: 20)
        try write(left, changed, bytes: 30)
        try write(right, changed, bytes: 31)
        try write(right, stale, bytes: 40)

        let plan = try plan(.mirrorLeftToRight)
        let outcome = run(plan)

        XCTAssertEqual(outcome.failures.map(\.message), [])
        XCTAssertEqual(outcome.completed, 3)
        XCTAssertEqual(try tree(right), try tree(left), "the mirror does not match")
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent(changed)).count, 30,
                       "the replacement did not land under the right name")
    }

    func testAMergeCopiesBothWaysAndNeverRemoves() throws {
        try write(left, "mine.txt", bytes: 10)
        try write(right, "yours.txt", bytes: 20)
        try write(right, "extra/deep.txt", bytes: 30)

        let plan = try plan(.merge)
        XCTAssertEqual(plan.removals, 0, "a merge must never remove anything")
        XCTAssertEqual(Set(plan.steps.map(\.relativePath)), ["mine.txt", "yours.txt", "extra"])
    }

    /// Two files of different lengths stamped with the same second: nothing in
    /// the metadata says which one is wanted, so the merge leaves both alone
    /// and says it did.
    func testAMergeLeavesAConflictItCannotDecideAlone() throws {
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try write(left, "notes.txt", bytes: 10, modified: stamp)
        try write(right, "notes.txt", bytes: 20, modified: stamp)
        try write(left, "other.txt", bytes: 5)

        let plan = try plan(.merge)
        XCTAssertEqual(plan.unresolved, ["notes.txt"])
        XCTAssertFalse(plan.steps.contains { $0.relativePath == "notes.txt" })
    }

    func testAMergeTakesTheNewerSideWhenThereIsOne() throws {
        try write(left, "notes.txt", bytes: 10,
                  modified: Date(timeIntervalSince1970: 1_700_000_000))
        try write(right, "notes.txt", bytes: 20,
                  modified: Date(timeIntervalSince1970: 1_600_000_000))

        let plan = try plan(.merge)
        let step = try XCTUnwrap(plan.steps.first)
        XCTAssertEqual(step.action, .replace)
        XCTAssertEqual(step.source?.display, left.path + "/notes.txt")
        XCTAssertEqual(step.target.display, right.path + "/notes.txt")
    }

    /// On a case-insensitive volume `README` and `readme` are two entries in
    /// the comparison and one name on disk. Writing before removing would put
    /// the new file where the old one still sits.
    func testRemovalsAreOrderedBeforeAnythingIsWritten() throws {
        try write(left, "a.txt", bytes: 10)
        try write(right, "b.txt", bytes: 10)
        try write(left, "c.txt", bytes: 10)
        try write(right, "c.txt", bytes: 11)

        let plan = try plan(.mirrorLeftToRight)
        let lastRemoval = plan.steps.lastIndex { $0.action == .remove } ?? -1
        let firstWrite = plan.steps.firstIndex { $0.action != .remove } ?? plan.steps.count
        XCTAssertLessThan(lastRemoval, firstWrite,
                          "every removal must come before the first write")
    }

    // MARK: - Refusals

    func testAMirrorIsRefusedWhenTheComparisonCouldNotReadEverything() throws {
        try write(left, "a.txt", bytes: 10)
        try write(right, "b.txt", bytes: 10)
        var comparison = try compare()
        comparison.unreadable = 3

        switch SyncPlanner.plan(comparison, direction: .mirrorLeftToRight) {
        case .success: XCTFail("a mirror must not be built on a partial comparison")
        case .failure(let f): XCTAssertEqual(f, .someFoldersUnreadable(3))
        }
        // A merge only ever adds, so an unreadable folder cannot make it delete
        // something it never saw.
        switch SyncPlanner.plan(comparison, direction: .merge) {
        case .success: break
        case .failure(let f): XCTFail("a merge should still be allowed: \(f)")
        }
    }

    func testWritingIntoAWholeVolumeIsRefused() throws {
        try write(left, "a.txt", bytes: 10)
        // A real comparison with the target swapped afterwards, because the
        // one thing that cannot be done is comparing something against "/".
        var comparison = try compare()
        comparison.right = "/"
        switch SyncPlanner.plan(comparison, direction: .mirrorLeftToRight) {
        case .success: XCTFail("mirroring onto a volume root must be refused")
        case .failure(let f): XCTAssertEqual(f, CompareRefusal.wouldWriteToAVolumeRoot("/"))
        }
    }

    func testAnExcludedTargetIsRefused() throws {
        try write(left, "a.txt", bytes: 10)
        let refusal = try refusal(.mirrorLeftToRight, excluded: [right.path])
        XCTAssertEqual(refusal, .onTheNeverTouchList(right.path))

        // The other direction writes into the left folder, which is not on the
        // list, so it is still allowed.
        XCTAssertNil(try self.refusal(.mirrorRightToLeft, excluded: [right.path]))
    }

    /// A comparison started from a folder in a startup-disk scan carries the
    /// Data volume's spelling (`/System/Volumes/Data/private/var/...`), which
    /// `realpath` keeps; the list holds the one a panel returns. The guard
    /// resolved the list's side only, so the two never met.
    func testAnExcludedTargetIsRefusedWhicheverSpellingTheComparisonCarries() throws {
        try write(left, "a.txt", bytes: 10)
        let onData = RootSet.startupDataVolume
        let comparison: FolderComparison
        switch FolderDiff.compare(left: onData + left.path, right: onData + right.path) {
        case .success(let c): comparison = c
        case .failure(let f): return XCTFail("comparison refused: \(f)")
        }
        XCTAssertEqual(comparison.right, onData + right.path,
                       "the comparison no longer carries the Data spelling")
        switch SyncPlanner.plan(comparison, direction: .mirrorLeftToRight, excluded: [right.path]) {
        case .success: XCTFail("a mirror onto a never-touch folder was planned")
        case .failure(let f): XCTAssertEqual(f, .onTheNeverTouchList(right.path))
        }

        // The list's own unresolved spelling, through /var.
        let unresolved = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(root.lastPathComponent).appendingPathComponent("right").path
        XCTAssertNotNil(try refusal(.mirrorLeftToRight, excluded: [unresolved]))
    }

    func testTwoFoldersThatAlreadyMatchProduceNoPlan() throws {
        try write(left, "a.txt", bytes: 10)
        try write(right, "a.txt", bytes: 10)
        XCTAssertEqual(try refusal(.mirrorLeftToRight), .nothingToDo)
    }

    // MARK: - Update: copy over, never delete

    func testAnUpdateCopiesWhatIsMissingAndNeverRemoves() throws {
        try write(left, "new.txt", bytes: 20)
        try write(right, "theirs.txt", bytes: 30)
        try write(left, "shared.txt", bytes: 10)
        try write(right, "shared.txt", bytes: 10)

        let plan = try plan(.updateLeftToRight)
        XCTAssertEqual(plan.removals, 0, "an update must never remove anything")
        XCTAssertEqual(Set(plan.steps.map(\.relativePath)), ["new.txt"],
                       "what only the right has is none of its business")
    }

    /// The difference between an update and a mirror: where the target was
    /// touched more recently, the update stops rather than overwriting work it
    /// cannot account for.
    func testAnUpdateWillNotOverwriteANewerTarget() throws {
        let older = Date(timeIntervalSince1970: 1_600_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_000_000)
        try write(left, "source-newer.txt", bytes: 10, modified: newer)
        try write(right, "source-newer.txt", bytes: 20, modified: older)
        try write(left, "target-newer.txt", bytes: 10, modified: older)
        try write(right, "target-newer.txt", bytes: 20, modified: newer)

        let plan = try plan(.updateLeftToRight)
        XCTAssertEqual(plan.steps.map(\.relativePath), ["source-newer.txt"])
        XCTAssertEqual(plan.unresolved, ["target-newer.txt"],
                       "and it says which one it left alone")
    }

    // MARK: - Freeing space by removing only what the other side already holds

    func testFreeingSpaceRemovesOnlyWhatTheOtherSideHas() throws {
        try write(left, "backed-up.bin", bytes: 500, fill: 1)
        try write(right, "backed-up.bin", bytes: 500, fill: 1)
        try write(left, "backed-up-folder/a.bin", bytes: 300, fill: 2)
        try write(right, "backed-up-folder/a.bin", bytes: 300, fill: 2)
        try write(left, "nowhere-else.bin", bytes: 900, fill: 3)

        let plan = try plan(.removeLeftDuplicates)
        XCTAssertTrue(plan.steps.allSatisfy { $0.action == .remove })
        XCTAssertEqual(Set(plan.steps.map(\.relativePath)),
                       ["backed-up.bin", "backed-up-folder"],
                       "the matching folder goes whole; the unique file is untouched")
        for step in plan.steps {
            XCTAssertTrue(step.target.isInside(RawPath(left.path)), step.target.display)
        }
        XCTAssertEqual(plan.bytesToWrite, 0)
        XCTAssertGreaterThan(plan.bytesToTrash, 0)
    }

    func testFreeingSpaceLeavesTheOnlyCopyOfAnythingWhereItIs() throws {
        try write(left, "only-here.bin", bytes: 400)
        try write(right, "only-there.bin", bytes: 400)
        // Nothing matches, so there is nothing that can safely go.
        XCTAssertEqual(try refusal(.removeLeftDuplicates), .nothingToDo)
        XCTAssertEqual(try refusal(.removeRightDuplicates), .nothingToDo)
    }

    /// The rule that makes this safe to offer at all. Two files can carry the
    /// same name and the same length and different bytes; once the deep check
    /// has said so, no direction may treat them as copies of each other.
    func testFreeingSpaceNeverRemovesSomethingTheContentCheckDisagreedWith() throws {
        try write(left, "looks-the-same.bin", bytes: 64, fill: 7)
        try write(right, "looks-the-same.bin", bytes: 64, fill: 9)
        try write(left, "really-the-same.bin", bytes: 64, fill: 5)
        try write(right, "really-the-same.bin", bytes: 64, fill: 5)

        let comparison = try compare()
        XCTAssertTrue(comparison.summary.inSync, "metadata cannot tell these apart")

        let checked = FolderDiff.verify(comparison)
        XCTAssertEqual(checked.differing, ["looks-the-same.bin"])

        switch SyncPlanner.plan(comparison, direction: .removeLeftDuplicates,
                                contentCheck: checked) {
        case .success(let plan):
            XCTAssertEqual(plan.steps.map(\.relativePath), ["really-the-same.bin"])
            XCTAssertEqual(plan.keptBecauseContentDiffers, ["looks-the-same.bin"])
        case .failure(let f): XCTFail("should have planned: \(f)")
        }
    }

    func testFreeingSpaceIsRefusedWhenAFolderCouldNotBeRead() throws {
        try write(left, "a.bin", bytes: 10)
        try write(right, "a.bin", bytes: 10)
        var comparison = try compare()
        comparison.unreadable = 2
        switch SyncPlanner.plan(comparison, direction: .removeRightDuplicates) {
        case .success: XCTFail("an unreadable folder can make two things look alike")
        case .failure(let f): XCTAssertEqual(f, .someFoldersUnreadable(2))
        }
    }

    func testFreeingSpaceActuallyFreesIt() throws {
        try write(left, "keep.bin", bytes: 400, fill: 1)
        try write(right, "keep.bin", bytes: 400, fill: 1)
        try write(left, "unique.bin", bytes: 700, fill: 2)

        let outcome = run(try plan(.removeLeftDuplicates))
        XCTAssertTrue(outcome.succeeded, "\(outcome.failures)")
        XCTAssertFalse(fm.fileExists(atPath: left.path + "/keep.bin"))
        XCTAssertTrue(fm.fileExists(atPath: left.path + "/unique.bin"),
                      "the one copy of something must survive")
        XCTAssertTrue(fm.fileExists(atPath: right.path + "/keep.bin"),
                      "and so must the copy that justified the removal")
    }

    // MARK: - Leaving decisions out

    func testUntickedDecisionsAreNotInThePlan() throws {
        try write(left, "one.txt", bytes: 10)
        try write(left, "two.txt", bytes: 20)
        try write(left, "three.txt", bytes: 30)

        let comparison = try compare()
        let two = try XCTUnwrap(comparison.entries.first { $0.relativePath == "two.txt" })
        switch SyncPlanner.plan(comparison, direction: .mirrorLeftToRight, skipping: [two.id]) {
        case .success(let plan):
            XCTAssertEqual(Set(plan.steps.map(\.relativePath)), ["one.txt", "three.txt"])
            XCTAssertEqual(plan.skipped, 1)
        case .failure(let f): XCTFail("should have planned: \(f)")
        }
    }

    func testLeavingEverythingOutIsRefusedRatherThanRunAsAnEmptyPlan() throws {
        try write(left, "one.txt", bytes: 10)
        let comparison = try compare()
        let all = Set(comparison.entries.map(\.id))
        switch SyncPlanner.plan(comparison, direction: .mirrorLeftToRight, skipping: all) {
        case .success: XCTFail("an empty plan is not a plan")
        case .failure(let f): XCTAssertEqual(f, .nothingToDo)
        }
    }

    // MARK: - Removing a copy that has become redundant

    func testRemovingACopyIsRefusedWhileItHoldsSomethingUnique() throws {
        try write(left, "shared.txt", bytes: 10)
        try write(right, "shared.txt", bytes: 10)
        try write(left, "only-here.txt", bytes: 5)

        let comparison = try compare()
        switch SyncPlanner.removeRedundant(comparison, side: .left) {
        case .success: XCTFail("the left copy is not redundant")
        case .failure(let f): XCTAssertEqual(f, .notRedundant)
        }
        // The right one is: everything it holds, the left holds too.
        switch SyncPlanner.removeRedundant(comparison, side: .right) {
        case .success(let plan):
            XCTAssertEqual(plan.steps.count, 1)
            XCTAssertEqual(plan.steps[0].action, .remove)
            XCTAssertEqual(plan.steps[0].target.display, right.path)
        case .failure(let f): XCTFail("the right copy is redundant: \(f)")
        }
    }

    func testRemovingACopyIsRefusedWhenTheTwoDisagreeOnAnything() throws {
        try write(left, "a.txt", bytes: 10)
        try write(right, "a.txt", bytes: 11)
        for side in [Side.left, .right] {
            switch SyncPlanner.removeRedundant(try compare(), side: side) {
            case .success: XCTFail("neither side is redundant when they differ")
            case .failure(let f): XCTAssertEqual(f, .notRedundant)
            }
        }
    }

    // MARK: - Carrying it out

    func testAMirrorMakesTheTargetMatchTheSource() throws {
        try write(left, "keep.txt", bytes: 10)
        try write(right, "keep.txt", bytes: 10)
        try write(left, "new/deep/file.bin", bytes: 25)
        try write(left, "changed.txt", bytes: 30)
        try write(right, "changed.txt", bytes: 31)
        try write(right, "stale/old.bin", bytes: 40)

        let outcome = run(try plan(.mirrorLeftToRight))
        XCTAssertTrue(outcome.succeeded, "\(outcome.failures)")

        XCTAssertEqual(try tree(left), try tree(right),
                       "after a mirror the two folders hold the same names at the same sizes")
        let after = try compare()
        XCTAssertTrue(after.summary.inSync, "\(after.summary)")
    }

    func testAMergeLeavesBothSidesHoldingEverything() throws {
        try write(left, "mine/a.bin", bytes: 10)
        try write(right, "yours/b.bin", bytes: 20)

        let outcome = run(try plan(.merge))
        XCTAssertTrue(outcome.succeeded, "\(outcome.failures)")
        XCTAssertEqual(outcome.bytesTrashed, 0, "a merge removes nothing")
        XCTAssertEqual(try tree(left), try tree(right))
    }

    /// Nothing is deleted, ever. The file a mirror removes and the older
    /// version it replaces both land in the Trash, where Put Back still works.
    func testEverythingRemovedGoesToTheTrash() throws {
        try write(left, "changed.txt", bytes: 30)
        try write(right, "changed.txt", bytes: 31)
        let doomed = try write(right, "stale.txt", bytes: 40)

        let outcome = run(try plan(.mirrorLeftToRight))
        XCTAssertEqual(outcome.trashed.count, 2, "the replaced file counts too")
        XCTAssertFalse(fm.fileExists(atPath: doomed.path))

        for item in outcome.trashed {
            let url = try XCTUnwrap(item.trashURL, "\(item.originalURL.path) left no trash URL")
            XCTAssertTrue(fm.fileExists(atPath: url.path),
                          "\(item.originalURL.lastPathComponent) is not in the Trash")
        }
    }

    /// A copy that shifts every date makes the next comparison report the whole
    /// folder as changed, and a mirror that runs twice would then rewrite
    /// everything it just wrote.
    func testCopyingCarriesTheModificationDateAcross() throws {
        let stamp = Date(timeIntervalSince1970: 1_234_567_890)
        try write(left, "file.bin", bytes: 100, modified: stamp)
        try write(left, "folder/inner.bin", bytes: 50, modified: stamp)

        XCTAssertTrue(run(try plan(.mirrorLeftToRight)).succeeded)

        for relative in ["file.bin", "folder/inner.bin"] {
            let attrs = try fm.attributesOfItem(atPath: right.path + "/" + relative)
            let date = try XCTUnwrap(attrs[.modificationDate] as? Date)
            XCTAssertEqual(date.timeIntervalSince1970, stamp.timeIntervalSince1970,
                           accuracy: 1, "\(relative) lost its date")
        }
    }

    /// The last check before the filesystem. A step aimed anywhere but the two
    /// folders being compared is refused here as well as at planning time.
    func testAStepAimedOutsideTheComparedFoldersIsRefused() throws {
        let outsider = try write(root, "outsider.txt", bytes: 10)
        try write(left, "a.txt", bytes: 10)

        var plan = try plan(.mirrorLeftToRight)
        plan.steps = [SyncStep(id: 0, action: .remove, relativePath: "outsider.txt",
                               source: nil, target: RawPath(outsider.path), isDirectory: false,
                               bytes: 10, replacedBytes: 0, syncProvider: nil, dataless: false)]
        let outcome = run(plan)
        XCTAssertEqual(outcome.completed, 0)
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: outsider.path), "it must still be there")
    }

    func testARunReportsAFailureRatherThanOverwritingSomethingThatReappeared() throws {
        try write(left, "a.txt", bytes: 10)
        var plan = try plan(.mirrorLeftToRight)
        XCTAssertEqual(plan.steps.count, 1)
        // Someone else put a file there between planning and running.
        try write(right, "a.txt", bytes: 99)
        plan.steps[0].action = .copy

        let outcome = run(plan)
        XCTAssertEqual(outcome.failures.count, 1, "a copy must not take the place of a live file")
        let size = try fm.attributesOfItem(atPath: right.path + "/a.txt")[.size] as? Int
        XCTAssertEqual(size, 99, "the file that was there is untouched")
    }

    // MARK: - The rule itself

    /// Nothing that acts on a path the user chose may delete it. The only way
    /// out is the Trash, and this is the check that says so about the source
    /// rather than about one code path somebody remembered to read.
    /// The command line cannot delete anything, and that is a fact about the
    /// build rather than a promise in the documentation: `diskmap` links the
    /// scan and the reports, and nothing that can move a file.
    ///
    /// Checked here because the enforcement is a line in Package.swift, and a
    /// line in a manifest is exactly the kind of thing somebody widens while
    /// making something else compile. `nm` on the built binary agrees: zero
    /// symbols from the actions target, against 556 in the app.
    func testTheCommandLineCannotReachAnythingThatDeletes() throws {
        let manifest = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Package.swift")
        let text = try String(contentsOf: manifest, encoding: .utf8)
        let target = try XCTUnwrap(text.range(of: #"executableTarget(name: "diskmap""#))
        let rest = text[target.upperBound...]
        // Up to the next target, so this reads one declaration and not the one
        // after it — `dmbench` next door does link the whole core.
        let end = rest.range(of: ".executableTarget")?.lowerBound
            ?? rest.range(of: ".testTarget")?.lowerBound ?? rest.endIndex
        let declaration = String(rest[..<end])

        for forbidden in ["DiskMapActions", "DiskMapCompare", "DiskMapCore"] {
            XCTAssertFalse(declaration.contains(forbidden),
                           "the command line now links \(forbidden), which can change the disk")
        }
    }

    func testNothingThatTouchesAChosenPathCanDelete() throws {
        // Every source file, not a list of five. The list was written when the
        // core was one target; splitting it moved three of the five and the
        // test went looking for them at their old paths. A named list also
        // never covers the file somebody adds tomorrow, which is the one this
        // is meant to catch.
        //
        // Three places delete legitimately and none of them is on a path a user
        // pointed at: the snapshot store pruning its own history, telemetry
        // rotating its own log, and the benchmark tool clearing its own fixture.
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let allowed = ["Snapshot.swift", "Telemetry.swift", "main.swift"]

        var offenders: [String] = []
        var checked = 0
        let walker = FileManager.default.enumerator(at: sources,
                                                    includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let name = url.lastPathComponent
            guard !allowed.contains(name) else { continue }
            checked += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (i, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                for call in ["removeItem", "unlink(", "rmdir(", "remove(atPath"]
                where code.contains(call) {
                    offenders.append("\(name):\(i + 1)  \(code)")
                }
            }
        }
        XCTAssertGreaterThan(checked, 40, "the walk found almost nothing to check")
        XCTAssertTrue(offenders.isEmpty, """
            these must go through FileManager.trashItem, not delete:
            \(offenders.joined(separator: "\n"))
            """)
    }
}
