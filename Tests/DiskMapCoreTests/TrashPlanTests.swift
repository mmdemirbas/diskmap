import XCTest
import DiskMapCore
@testable import DiskMapScan

/// These tests never delete anything. The planner only decides; the deleting is
/// a separate step, and every rule here exists so that step cannot be asked to
/// do something unrecoverable.
final class TrashPlanTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var store: NodeStore!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: FileManager.default.temporaryDirectory.path)
            .appendingPathComponent("dmtrash-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func write(_ path: String, _ bytes: Int) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    private func scan() { store = DiskScanner().scan(ScanOptions(rootPath: root.path)).store }

    /// Temporary directories are reached through a symlink, and the store
    /// stores the resolved form. Comparisons have to use the same one.
    private func real(_ path: String) -> String {
        let url = path.isEmpty ? root! : root.appendingPathComponent(path)
        return canonicalPath(url.path) ?? url.path
    }

    private func node(_ path: String) throws -> Int32 {
        try XCTUnwrap(store.find(path: root.appendingPathComponent(path).path))
    }

    private func plan(_ selected: [Int32], groups: [[Int32]] = [],
                      sync: SyncRoots = SyncRoots(roots: [])) -> Result<TrashPlan, TrashRefusal> {
        TrashPlanner.plan(store: store, selected: Set(selected), groups: groups, syncRoots: sync)
    }

    private func success(_ result: Result<TrashPlan, TrashRefusal>) throws -> TrashPlan {
        switch result {
        case .success(let plan): return plan
        case .failure(let refusal): XCTFail("refused: \(refusal)"); throw refusal
        }
    }

    private func refusal(_ result: Result<TrashPlan, TrashRefusal>) throws -> TrashRefusal {
        switch result {
        case .success(let plan): XCTFail("planned \(plan.items.count) items instead of refusing")
            throw TrashRefusal.nothingSelected
        case .failure(let refusal): return refusal
        }
    }

    // MARK: - The ordinary case

    func testPlansWhatWasSelectedWithItsSize() throws {
        try write("a/one.bin", 40_000)
        try write("b/one.bin", 40_000)
        scan()
        let plan = try success(plan([try node("a/one.bin")]))
        XCTAssertEqual(plan.items.count, 1)
        let only = try XCTUnwrap(plan.items.first)
        XCTAssertEqual(only.name, "one.bin")
        XCTAssertEqual(plan.bytes, 40_960)
        XCTAssertNil(only.syncProvider)
    }

    func testNothingSelectedIsARefusal() throws {
        try write("a/one.bin", 40_000)
        scan()
        XCTAssertEqual(try refusal(plan([])), .nothingSelected)
    }

    // MARK: - Never leave nothing behind

    /// "Delete the duplicates" never meant "delete the original too". A group
    /// the app itself called copies must keep a member.
    func testSelectingEveryCopyIsRefused() throws {
        try write("a/clip.mov", 40_000)
        try write("b/clip.mov", 40_000)
        scan()
        let copies = [try node("a/clip.mov"), try node("b/clip.mov")]
        XCTAssertEqual(try refusal(plan(copies, groups: [copies])), .wouldRemoveEveryCopy("clip.mov"))
    }

    func testSelectingAllButOneCopyIsAllowed() throws {
        try write("a/clip.mov", 40_000)
        try write("b/clip.mov", 40_000)
        try write("c/clip.mov", 40_000)
        scan()
        let copies = [try node("a/clip.mov"), try node("b/clip.mov"), try node("c/clip.mov")]
        let plan = try success(plan(Array(copies.prefix(2)), groups: [copies]))
        XCTAssertEqual(plan.items.count, 2)
    }

    /// The subtle one. Selecting one copy and the *folder holding* the other
    /// destroys both, and neither selection looks dangerous on its own.
    func testAFolderThatSwallowsTheLastCopyIsRefused() throws {
        try write("keep/clip.mov", 40_000)
        try write("other/clip.mov", 40_000)
        scan()
        let copies = [try node("keep/clip.mov"), try node("other/clip.mov")]
        let selection = [try node("keep"), try node("other/clip.mov")]
        XCTAssertEqual(try refusal(plan(selection, groups: [copies])),
                       .wouldRemoveEveryCopy("clip.mov"))
    }

    /// The mirror image of the case above. Two folders the app called copies,
    /// one of them selected whole and a file *inside the other* selected too:
    /// the second folder is still there, so it read as the copy that stays —
    /// but the file that went from it was the last one of its kind, its twin
    /// having gone with the first folder. The copy report does not list files
    /// inside matched folders separately, so no other group stood guard.
    func testAFileTakenFromTheSurvivingFolderCopyIsRefused() throws {
        for side in ["a", "b"] {
            try write("\(side)/x.bin", 40_000)
            try write("\(side)/y.bin", 50_000)
        }
        scan()
        let folders = [try node("a"), try node("b")]
        let selection = [try node("a"), try node("b/x.bin")]
        XCTAssertEqual(try refusal(plan(selection, groups: [folders])),
                       .wouldRemoveEveryCopy("a"))
    }

    /// Something inside the surviving copy may go when the app knows another
    /// copy of *it* is staying: nothing is then lost.
    func testAFileTakenFromTheSurvivingFolderIsAllowedWhenItsOwnCopyStays() throws {
        for side in ["a", "b"] {
            try write("\(side)/x.bin", 40_000)
            try write("\(side)/y.bin", 50_000)
        }
        try write("c/x.bin", 40_000)
        scan()
        let folders = [try node("a"), try node("b")]
        let files = [try node("b/x.bin"), try node("c/x.bin")]
        let plan = try success(plan([try node("a"), try node("b/x.bin")], groups: [folders, files]))
        XCTAssertEqual(plan.items.count, 2)
    }

    /// A tick inside a folder that has since gone to the Trash. The folder is
    /// marked removed and what was inside it is not, so the planner, asking
    /// each node only about itself, planned the tick with its old size: the
    /// total counted bytes no longer on the disk, and the move failed.
    func testAnItemInsideARemovedFolderIsAlreadyGone() throws {
        try write("old/inside.bin", 40_000)
        try write("other.bin", 40_000)
        scan()
        let inside = try node("old/inside.bin")
        store.flags[Int(try node("old"))] |= NodeFlags.removed.rawValue

        let plan = try success(plan([inside, try node("other.bin")]))
        XCTAssertEqual(plan.items.map(\.name), ["other.bin"])
        XCTAssertEqual(plan.alreadyGone, 1)
        XCTAssertTrue(TrashPlanner.review(store: store, selected: [inside]).isEmpty)
    }

    /// Two names for one file. The scan gives the bytes to the first name it
    /// meets, so trashing that name was planned — and announced afterwards —
    /// as freeing the whole file, while the other name keeps every byte on
    /// the disk. Trashing both names is what frees it.
    func testTrashingOneNameOfAHardLinkedFileFreesNothing() throws {
        try write("a/movie.bin", 400_000)
        try fm.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        try fm.linkItem(at: root.appendingPathComponent("a/movie.bin"),
                        to: root.appendingPathComponent("b/movie.bin"))
        scan()
        let names = [try node("a/movie.bin"), try node("b/movie.bin")]
        let keeper = try XCTUnwrap(names.first { store.totalPhysical[Int($0)] > 0 })

        XCTAssertEqual(try success(plan([keeper])).bytes, 0,
                       "one name of a file with two was planned as freeing the file")
        XCTAssertGreaterThan(try success(plan(names)).bytes, 0)
    }

    /// A group whose members are already gone cannot be protected by keeping
    /// one of them, and must not be silently ignored either.
    func testAGroupWithNoLivingMemberIsRefused() throws {
        try write("a/clip.mov", 40_000)
        try write("b/clip.mov", 40_000)
        try write("c/other.bin", 40_000)
        scan()
        let copies = [try node("a/clip.mov"), try node("b/clip.mov")]
        store.flags[Int(copies[0])] |= NodeFlags.removed.rawValue
        let selection = [copies[1]]
        XCTAssertEqual(try refusal(plan(selection, groups: copies.map { _ in copies })),
                       .wouldRemoveEveryCopy("clip.mov"))
    }

    // MARK: - Never trash the ground you are standing on

    /// A share with no Trash — the NFS share checked on 2026-09-28 was one —
    /// is refused at planning, before the confirmation, and by the volume's
    /// name. The disk the tests run on has a Trash, so the real check has
    /// nothing to refuse here.
    func testAVolumeWithoutATrashIsRefusedBeforeTheConfirmation() throws {
        try write("a/one.bin", 40_000)
        scan()
        let item = try node("a/one.bin")
        XCTAssertNil(FileActions.volumeWithoutTrash([store.url(item)]))
        XCTAssertEqual(try refusal(TrashPlanner.plan(store: store, selected: [item],
                                                     volumeWithoutTrash: { _ in "Share" })),
                       .noTrashOnVolume("Share"))
    }

    /// The folders themselves, by the path the tree shows; never what is in
    /// them, which is where the space is.
    func testTheFoldersMacOSDependsOnAreKnownByTheirExactPath() {
        let refused = ["/", "/System", "/Library", "/Applications", "/Users", "/usr", "/private",
                       "/Users/md", "/Users/Shared", "/Users/md/Library", "/Users/md/Documents",
                       "/Users/md/Downloads", "/Users/md/Library/Keychains",
                       "/Users/md/Library/Mobile Documents", "/Users/md/Library/Containers"]
        let allowed = ["/Users/md/Library/Caches", "/Users/md/Library/Caches/com.apple.Safari",
                       "/Users/md/Downloads/old.dmg", "/Users/md/Documents/Projects",
                       "/Users/md/dev", "/Library/Caches", "/Applications/Xcode.app",
                       "/Users/md/Library/Containers/com.example.app", "/Volumes/Backup",
                       "/usr/local", "/Users/md/Library/Keychains-old"]
        for p in refused { XCTAssertTrue(TrashPlanner.macOSDependsOn(p), p) }
        for p in allowed { XCTAssertFalse(TrashPlanner.macOSDependsOn(p), p) }
    }

    /// The planner asks, and refuses the folder while still planning what is
    /// inside it. The rule is swapped for one naming a temporary folder, since
    /// a test cannot scan the real ones.
    func testAFolderMacOSDependsOnIsRefusedAndItsContentsAreNot() throws {
        try write("Library/big.bin", 40_000)
        scan()
        let library = try node("Library"), inside = try node("Library/big.bin")
        let libraryPath = store.path(library)
        let rule: (String) -> Bool = { $0 == libraryPath }
        XCTAssertEqual(try refusal(TrashPlanner.plan(store: store, selected: [library], macOSDependsOn: rule)),
                       .macOSDependsOnIt(libraryPath))
        let plan = try success(TrashPlanner.plan(store: store, selected: [inside], macOSDependsOn: rule))
        XCTAssertEqual(plan.items.map(\.node), [inside])
    }

    func testAScanRootIsRefused() throws {
        try write("a/one.bin", 40_000)
        scan()
        XCTAssertEqual(try refusal(plan([0])), .includesAScanRoot(real("")))
    }

    /// Scanning several folders puts a synthetic parent at node zero and the
    /// roots themselves at one, two, three. So "is this a scan root" cannot be
    /// answered by comparing the id to zero — which is exactly the check the
    /// single-item Trash in the interface was making before it was routed
    /// through here, and it would have taken a whole scanned folder.
    func testAScanRootIsRefusedWhenItIsNotNodeZero() throws {
        try write("left/one.bin", 40_000)
        try write("right/two.bin", 40_000)
        store = DiskScanner().scan(ScanOptions(roots: [root.appendingPathComponent("left").path,
                                                       root.appendingPathComponent("right").path]))
            .store
        XCTAssertTrue(store.isMultiRoot)
        let second = try XCTUnwrap(store.find(path: real("right")))
        XCTAssertGreaterThan(second, 0, "the case the old check could not see")
        XCTAssertEqual(try refusal(plan([second])), .includesAScanRoot(real("right")))
    }

    /// The containment rule the plan leans on, on its own. Getting this wrong
    /// is how a folder appears to swallow its neighbour.
    func testContainmentIsByWholePathComponents() {
        XCTAssertTrue(RootSet.isInside("/a/b", "/a/b"))
        XCTAssertTrue(RootSet.isInside("/a/b/c", "/a/b"))
        XCTAssertTrue(RootSet.isInside("/a", "/"))
        XCTAssertFalse(RootSet.isInside("/a/bc", "/a/b"))
        XCTAssertFalse(RootSet.isInside("/a/b", "/a/b/c"))
        XCTAssertFalse(RootSet.isInside("/other", "/a"))
    }

    // MARK: - Do not ask the filesystem to do the same work twice

    func testAnItemInsideASelectedFolderIsDroppedFromThePlan() throws {
        try write("bundle/inner/file.bin", 40_000)
        try write("bundle/other.bin", 10_000)
        scan()
        let plan = try success(plan([try node("bundle"),
                                     try node("bundle/inner/file.bin"),
                                     try node("bundle/other.bin")]))
        XCTAssertEqual(plan.items.map(\.name), ["bundle"])
        XCTAssertEqual(plan.coveredByAnAncestor, 2)
        // The folder's own total, counted once.
        XCTAssertEqual(plan.bytes, 53_248)
    }

    /// A sibling whose name merely starts with the same letters is not inside.
    func testASimilarlyNamedSiblingIsNotTreatedAsContained() throws {
        try write("dev/a.bin", 40_000)
        try write("development/b.bin", 40_000)
        scan()
        let plan = try success(plan([try node("dev"), try node("development")]))
        XCTAssertEqual(plan.items.count, 2)
        XCTAssertEqual(plan.coveredByAnAncestor, 0)
    }

    func testItemsTheTreeAlreadyCallsGoneAreDropped() throws {
        try write("a/one.bin", 40_000)
        try write("a/two.bin", 40_000)
        scan()
        let gone = try node("a/one.bin")
        store.flags[Int(gone)] |= NodeFlags.removed.rawValue
        let plan = try success(plan([gone, try node("a/two.bin")]))
        XCTAssertEqual(plan.items.map(\.name), ["two.bin"])
        XCTAssertEqual(plan.alreadyGone, 1)
    }

    // MARK: - Say when a deletion leaves the machine

    func testItemsInsideASyncRootCarryTheProviderName() throws {
        try write("Library/CloudStorage/GoogleDrive-someone@example.com/work/big.mov", 40_000)
        try write("local/big.mov", 40_000)
        scan()
        let sync = SyncRoots.detected(home: root.path)
        XCTAssertEqual(sync.roots.count, 1)

        let plan = try success(plan([
            try node("Library/CloudStorage/GoogleDrive-someone@example.com/work/big.mov"),
            try node("local/big.mov"),
        ], sync: sync))
        XCTAssertEqual(plan.items.count, 2)
        XCTAssertEqual(plan.synced.count, 1)
        XCTAssertEqual(plan.synced.first?.syncProvider, "Google Drive")
    }

    func testProviderNamesDropTheAccount() {
        XCTAssertEqual(SyncRoots.providerName("GoogleDrive-someone@example.com"), "Google Drive")
        XCTAssertEqual(SyncRoots.providerName("Dropbox-Personal"), "Dropbox")
        XCTAssertEqual(SyncRoots.providerName("OneDrive-Personal"), "OneDrive")
        XCTAssertEqual(SyncRoots.providerName("Box-Box"), "Box")
    }

    func testICloudDriveCountsAsASyncRoot() throws {
        try fm.createDirectory(at: root.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"),
                               withIntermediateDirectories: true)
        try write("Library/Mobile Documents/com~apple~CloudDocs/note.txt", 1_000)
        scan()
        let sync = SyncRoots.detected(home: root.path)
        XCTAssertEqual(sync.provider(for: real("Library/Mobile Documents/com~apple~CloudDocs/note.txt")),
                       "iCloud Drive")
        XCTAssertNil(sync.provider(for: real("elsewhere/note.txt")))
    }
}

/// The review is what the user is shown before anything moves. It has to carry
/// the whole decision, not just the half that gets deleted.
extension TrashPlanTests {
    private func review(_ selected: [Int32], groups: [[Int32]] = [],
                        sync: SyncRoots = SyncRoots(roots: [])) -> [ReviewGroup] {
        TrashPlanner.review(store: store, selected: Set(selected),
                            groups: groups, syncRoots: sync)
    }

    /// Picking one copy has to show the others, or the choice is being made
    /// blind: "delete this one" means nothing without "and keep that one".
    func testSelectingOneCopyShowsTheWholeGroup() throws {
        try write("a/clip.mov", 40_000)
        try write("b/clip.mov", 40_000)
        try write("c/clip.mov", 40_000)
        scan()
        let copies = [try node("a/clip.mov"), try node("b/clip.mov"), try node("c/clip.mov")]
        let groups = review([copies[0]], groups: [copies])
        XCTAssertEqual(groups.count, 1)
        XCTAssertTrue(groups[0].isCopyGroup)
        XCTAssertEqual(Set(groups[0].members.map(\.node)), Set(copies))
    }

    func testAnItemThatIsNotACopyStandsAlone() throws {
        try write("downloads/installer.dmg", 40_000)
        scan()
        let groups = review([try node("downloads/installer.dmg")])
        XCTAssertEqual(groups.count, 1)
        XCTAssertFalse(groups[0].isCopyGroup)
        XCTAssertEqual(groups[0].members.count, 1)
    }

    func testTheBiggestDecisionComesFirst() throws {
        try write("small/a.bin", 10_000)
        try write("big/b.bin", 400_000)
        scan()
        let groups = review([try node("small/a.bin"), try node("big/b.bin")])
        XCTAssertEqual(groups.map(\.name), ["b.bin", "a.bin"])
    }

    func testAMemberInsideASyncRootIsMarkedInTheReview() throws {
        try write("Library/CloudStorage/GoogleDrive-someone@example.com/x/clip.mov", 40_000)
        try write("local/clip.mov", 40_000)
        scan()
        let copies = [
            try node("Library/CloudStorage/GoogleDrive-someone@example.com/x/clip.mov"),
            try node("local/clip.mov"),
        ]
        let groups = review([copies[0]], groups: [copies],
                            sync: SyncRoots.detected(home: root.path))
        let providers = groups[0].members.compactMap(\.syncProvider)
        XCTAssertEqual(providers, ["Google Drive"])
    }

    /// A group nobody selected anything from is not a decision being made.
    func testUntouchedGroupsAreNotShown() throws {
        try write("a/clip.mov", 40_000)
        try write("b/clip.mov", 40_000)
        try write("elsewhere/other.bin", 40_000)
        scan()
        let copies = [try node("a/clip.mov"), try node("b/clip.mov")]
        let groups = review([try node("elsewhere/other.bin")], groups: [copies])
        XCTAssertEqual(groups.map(\.name), ["other.bin"])
    }

    func testAGroupIsIdentifiedByItsMembersNotByOneOfThem() {
        XCTAssertEqual(TrashPlanner.key([1, 2, 3]), TrashPlanner.key([3, 2, 1]))
        XCTAssertNotEqual(TrashPlanner.key([1, 2, 3]), TrashPlanner.key([1, 2, 4]))
    }
}

/// Paths the user has put on the never-touch list.
extension TrashPlanTests {
    func testAnExcludedPathIsDroppedFromThePlanNotRefused() throws {
        try write("keep-out/big.bin", 40_000)
        try write("ordinary/big.bin", 40_000)
        scan()
        let result = TrashPlanner.plan(
            store: store,
            selected: [try node("keep-out/big.bin"), try node("ordinary/big.bin")],
            excluded: [real("keep-out")])
        let plan = try success(result)
        XCTAssertEqual(plan.items.map(\.name), ["big.bin"])
        XCTAssertEqual(plan.items[0].path, real("ordinary/big.bin"))
        XCTAssertEqual(plan.excluded, 1)
    }

    /// Excluding a folder covers what is inside it, but not a sibling whose
    /// name merely starts the same way.
    func testExclusionCoversContentsAndNotSimilarSiblings() throws {
        try write("drive/inner/big.bin", 40_000)
        try write("drivers/big.bin", 40_000)
        scan()
        let plan = try success(TrashPlanner.plan(
            store: store,
            selected: [try node("drive/inner/big.bin"), try node("drivers/big.bin")],
            excluded: [real("drive")]))
        XCTAssertEqual(plan.items.map(\.path), [real("drivers/big.bin")])
    }

    /// An excluded copy still counts as a survivor: it is not being removed, so
    /// the group is not being emptied.
    func testAnExcludedCopyStillCountsAsSurviving() throws {
        try write("archive/clip.mov", 40_000)
        try write("working/clip.mov", 40_000)
        scan()
        let copies = [try node("archive/clip.mov"), try node("working/clip.mov")]
        let plan = try success(TrashPlanner.plan(
            store: store, selected: Set(copies), groups: [copies],
            excluded: [real("archive")]))
        XCTAssertEqual(plan.items.map(\.path), [real("working/clip.mov")])
        XCTAssertEqual(plan.excluded, 1)
    }

    /// Trashing a folder takes everything in it. A folder holding something on
    /// the never-touch list was planned like any other, so the item the user
    /// said never to touch went to the Trash inside its parent. The sync
    /// planner already refuses a target in either direction of containment.
    func testAFolderHoldingAnExcludedPathIsDroppedFromThePlan() throws {
        try write("projects/keep-out/notes.txt", 40_000)
        try write("projects/old/big.bin", 40_000)
        try write("other/big.bin", 40_000)
        scan()
        let plan = try success(TrashPlanner.plan(
            store: store, selected: [try node("projects"), try node("other/big.bin")],
            excluded: [real("projects/keep-out")]))
        XCTAssertEqual(plan.items.map(\.path), [real("other/big.bin")],
                       "the folder holding a never-touch path was planned for the Trash")
        XCTAssertEqual(plan.excluded, 1)

        let review = TrashPlanner.review(store: store, selected: [try node("projects")],
                                         excluded: [real("projects/keep-out")])
        XCTAssertTrue(review.isEmpty, "the review offered what the plan will not do")
    }

    /// The list holds what a person picked; the tree holds what the walk
    /// resolved. A temporary folder is reached through /var -> /private/var,
    /// and the list may hold the unresolved spelling — a path typed into the
    /// panel's Go to Folder, or saved by an older version. Compared as text,
    /// the file the user said never to touch was planned for the Trash.
    func testANeverTouchPathSpelledThroughASymlinkStillCovers() throws {
        try write("keep-out/big.bin", 40_000)
        try write("ordinary/big.bin", 40_000)
        scan()
        let unresolved = root.appendingPathComponent("keep-out").path
        XCTAssertNotEqual(unresolved, real("keep-out"), "the fixture no longer goes through a symlink")
        let plan = try success(TrashPlanner.plan(
            store: store,
            selected: [try node("keep-out/big.bin"), try node("ordinary/big.bin")],
            excluded: [unresolved]))
        XCTAssertEqual(plan.items.map(\.path), [real("ordinary/big.bin")],
                       "a never-touch path spelled through a symlink was planned for the Trash")
        XCTAssertEqual(plan.excluded, 1)
        XCTAssertTrue(TrashPlanner.review(store: store, selected: [try node("keep-out/big.bin")],
                                          excluded: [unresolved]).isEmpty)
    }

    /// A scan of the startup disk walks the Data volume, so the tree holds
    /// `/System/Volumes/Data/Users/...` while a panel, a drop and Finder all
    /// say `/Users/...`. `realpath` does not cross a firmlink, so resolving
    /// alone does not make the two agree. Here the tree is rooted at the Data
    /// spelling of the fixture and the list holds the one a panel returns.
    func testANeverTouchPathMatchesTheDataVolumeSpellingOfTheTree() throws {
        try write("keep-out/big.bin", 40_000)
        try write("ordinary/big.bin", 40_000)
        let onData = RootSet.startupDataVolume + real("")
        store = DiskScanner().scan(ScanOptions(rootPath: onData)).store
        XCTAssertEqual(store.path(0), onData, "the tree is no longer held in the Data spelling")
        let keep = try XCTUnwrap(store.find(path: onData + "/keep-out/big.bin"))
        let ordinary = try XCTUnwrap(store.find(path: onData + "/ordinary/big.bin"))
        let plan = try success(TrashPlanner.plan(store: store, selected: [keep, ordinary],
                                                 excluded: [real("keep-out")]))
        XCTAssertEqual(plan.items.map(\.name), ["big.bin"])
        XCTAssertEqual(plan.excluded, 1,
                       "a never-touch path a panel returned did not cover the startup disk's tree")

        // And the other way round: a list entry in the Data spelling (one
        // taken from such a tree) covers a tree rooted at the usual one.
        scan()
        let plan2 = try success(TrashPlanner.plan(
            store: store, selected: [try node("keep-out/big.bin"), try node("ordinary/big.bin")],
            excluded: [onData + "/keep-out"]))
        XCTAssertEqual(plan2.excluded, 1)
    }

    /// The panel returns the case the disk holds, but a list saved by hand or
    /// by an older version may not; the volume treats the two as one folder.
    func testANeverTouchPathInAnotherCaseStillCoversOnACaseInsensitiveVolume() throws {
        try write("keep-out/big.bin", 40_000)
        try write("ordinary/big.bin", 40_000)
        scan()
        let shouted = root.appendingPathComponent("KEEP-OUT").path
        guard fm.fileExists(atPath: shouted) else {
            throw XCTSkip("the temporary folder's volume tells cases apart")
        }
        let plan = try success(TrashPlanner.plan(
            store: store,
            selected: [try node("keep-out/big.bin"), try node("ordinary/big.bin")],
            excluded: [shouted]))
        XCTAssertEqual(plan.excluded, 1)
    }

    func testAnExcludedItemIsNotEvenShownAsADecision() throws {
        try write("keep-out/big.bin", 40_000)
        scan()
        let groups = TrashPlanner.review(store: store,
                                         selected: [try node("keep-out/big.bin")],
                                         excluded: [real("keep-out")])
        XCTAssertTrue(groups.isEmpty)
    }
}
