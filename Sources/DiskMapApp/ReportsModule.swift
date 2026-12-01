import Combine
import DiskMapCore
import SwiftUI

/// *What is in here, and what is in here twice* — the whole-subtree reports,
/// separated from the panels that show them.
///
/// Sixth of the seven extractions. It carries the biggest walk in the app: the
/// summary is one pass over the subtree, and copies are a second pass plus a
/// signature over every folder. Both are why this is computed when somebody
/// asks rather than kept up to date.
///
/// What it does *not* take: the tree, the signature cache, and the question of
/// *whether* copies are wanted. The first two belong to the session and are
/// shared with the other modules, so they arrive as arguments. The third is a
/// fact about which tools are open, which is the app's business and not this
/// object's — it is told, not asked.
@MainActor
final class ReportsModule: ObservableObject {
    @Published var summary: SubtreeSummary?
    @Published var largeFiles: [LargeFile] = []
    @Published var duplicates: [DuplicateEntry] = []
    @Published var folderMatches: [FolderEntry] = []
    @Published var summarizing = false

    /// The rows on screen answer the previous question — another folder, or
    /// the other size — while the new answer is worked out.
    ///
    /// They stay up, dimmed, rather than the list going blank for a spinner:
    /// the old rows are still the best picture of the disk there is, and a
    /// blank list says nothing at all. What they must not be is acted on. A
    /// row of the folder just left is not a row of this one, so a screen
    /// showing stale rows takes no ticks, no Trash and no selection from them.
    ///
    /// Only a different question makes them stale. Copies asked for the first
    /// time in the same folder is a longer walk, not another answer for the
    /// largest files, and those rows stay as live as they were.
    @Published private(set) var stale = false

    /// What the walk is doing right now, or nil when nothing is walking.
    ///
    /// Copies take minutes on a large disk and the screen used to say "Working…"
    /// for all of them, which is the same thing a hang says.
    @Published private(set) var progress: MatchProgress?
    @Published var openMatches: Set<Int64> = []

    /// Deep verification, per match: reading every byte to answer "are these
    /// really the same".
    @Published var verifications: [Int64: VerifyStatus] = [:]
    private var verifyTokens: [Int64: CancelToken] = [:]

    /// Every set of things the app called copies of each other, so the planner
    /// can refuse to empty one. Not private so the review-flow tests can seed a
    /// group without running the report.
    var matchGroups: [[Int32]] = []

    /// Called once a report has landed. The tick list belongs to the report it
    /// was made against, and deciding what happens to it is the app's business
    /// rather than this object's.
    /// It is handed the sets of copies the previous report listed, because a
    /// tick that was vouched for by one of those is treated differently from
    /// one that never was.
    var onLoaded: ((_ previousGroups: [[Int32]]) -> Void)?

    /// What trashing every extra copy would free, counted once. Not the sum
    /// of the rows: matches nest, and the rows then share bytes.
    @Published var reclaimable: Int64 = 0

    /// The walk in flight, so a tree that keeps moving cannot leave two of
    /// them running at once. They would both finish, both write, and the one
    /// that happened to be slower would win.
    private var task: Task<Void, Never>?
    /// True from a load's start until its answer lands, quiet loads too:
    /// `summarizing` only says whether the screen shows it.
    private var walking = false

    /// What the rows on screen were computed for. A reload that asks the same
    /// question of the same tree is the tree having moved, not the user having
    /// asked for something else — so the rows stay up until the new ones are
    /// ready, instead of the list going blank and coming back every time a
    /// file changes somewhere on the disk.
    private var shown: (tree: ObjectIdentifier, root: Int32, physical: Bool, duplicates: Bool)?

    /// How long the last walk took and when it ended. The app spaces live
    /// refreshes by these, so a report that costs a minute is not recomputed
    /// every second a build is writing files.
    private(set) var lastDuration: TimeInterval = 0
    private(set) var lastFinished = Date.distantPast

    /// Walking eleven million nodes takes a moment, so it runs off the main
    /// thread and only when something is actually showing a report.
    func load(tree: LiveTree, root: Int32, physical: Bool,
              includeDuplicates: Bool, cache: SignatureCache) {
        // The checks this reload has to answer for: each is looked at again
        // once the new report is in, against what its files were when it began.
        let checks = includeDuplicates ? verifyPrints : [:]
        let asking = (tree: ObjectIdentifier(tree), root: root, physical: physical,
                      duplicates: includeDuplicates)
        // Quiet when the answer on screen is to this same question. Copies
        // asked for the first time are a new question even in the same folder.
        let quiet = shown.map {
            $0.tree == asking.tree && $0.root == root && $0.physical == physical
                && ($0.duplicates || !includeDuplicates)
        } ?? false
        if !quiet {
            summarizing = true
            progress = MatchProgress(phase: .measuring, done: 0, total: 0)
            stale = summary != nil && shown.map {
                $0.tree != asking.tree || $0.root != root || $0.physical != physical
            } ?? true
        }
        let started = Date()
        // The tree's own counter, not the view's: retyping a filter must not
        // throw away a hash pass that is still valid.
        let revision = tree.changeCount
        task?.cancel()
        walking = true
        task = Task { [weak self] in
            // The walk runs off the main thread and reports back onto it. The
            // hop is per message, not per node: the passes throttle their own
            // reporting for exactly this reason.
            let report: MatchProgress.Report = { [weak self] step in
                Task { @MainActor in
                    guard self?.summarizing == true else { return }
                    self?.progress = step
                }
            }
            let (computed, prints) = await Task.detached(priority: .userInitiated) {
                let data = Self.report(tree: tree, root: root, physical: physical,
                                       includeDuplicates: includeDuplicates,
                                       cache: cache, revision: revision, onProgress: report)
                return (data, Self.fingerprints(tree, checks))
            }.value
            guard !Task.isCancelled, let self else { return }
            self.walking = false
            self.shown = asking
            self.lastDuration = Date().timeIntervalSince(started)
            self.lastFinished = Date()
            self.apply(computed)
            if includeDuplicates { self.settleChecks(checks, now: prints) }
        }
    }

    /// Blocking report used by the offscreen renderer, which has no async pass.
    /// Takes over from anything already running: this answer is the newer one.
    func loadSynchronously(tree: LiveTree, root: Int32, physical: Bool,
                           includeDuplicates: Bool, cache: SignatureCache) {
        task?.cancel()
        shown = (ObjectIdentifier(tree), root, physical, includeDuplicates)
        let checks = includeDuplicates ? verifyPrints : [:]
        apply(Self.report(tree: tree, root: root, physical: physical,
                          includeDuplicates: includeDuplicates,
                          cache: cache, revision: tree.changeCount))
        if includeDuplicates { settleChecks(checks, now: Self.fingerprints(tree, checks)) }
    }

    private func apply(_ computed: ReportData) {
        summary = computed.summary
        largeFiles = computed.largest
        duplicates = computed.duplicates
        folderMatches = computed.folders
        reclaimable = computed.reclaimable
        let before = matchGroups
        matchGroups = computed.folders.map { $0.copies.map(\.id) }
            + computed.duplicates.map { $0.copies.map(\.id) }
        summarizing = false
        stale = false
        progress = nil
        onLoaded?(before)
    }

    /// Takes nodes that have just gone to the Trash out of the rows on screen,
    /// at once.
    ///
    /// The reload that follows is quiet — the old rows stay up until the new
    /// ones are ready — and without this a trashed file would sit in the list
    /// for that long, tickable, on the screen whose rows lead to the Trash. A
    /// set left with one member is no longer a set of copies and goes too.
    func forget(_ nodes: Set<Int32>) {
        guard !nodes.isEmpty else { return }
        largeFiles.removeAll { nodes.contains($0.id) }
        duplicates = duplicates.compactMap { entry in
            let left = entry.copies.filter { !nodes.contains($0.id) }
            guard left.count != entry.copies.count else { return entry }
            guard left.count > 1 else { return nil }
            return DuplicateEntry(id: entry.id, name: entry.name, bytes: entry.bytes,
                                  reclaimable: entry.bytes * Int64(left.count - 1),
                                  readBytes: entry.bytes * Int64(left.count), copies: left)
        }
        folderMatches = folderMatches.compactMap { entry in
            let left = entry.copies.filter { !nodes.contains($0.id) }
            guard left.count != entry.copies.count else { return entry }
            guard left.count > 1 else { return nil }
            return FolderEntry(id: entry.id, name: entry.name, bytes: entry.bytes,
                               reclaimable: (entry.bytes - entry.cloned) * Int64(left.count - 1),
                               exact: entry.exact, sharedItems: entry.sharedItems,
                               comparedItems: entry.comparedItems,
                               readBytes: entry.bytes * Int64(left.count), copies: left,
                               cloned: entry.cloned)
        }
        matchGroups = folderMatches.map { $0.copies.map(\.id) }
            + duplicates.map { $0.copies.map(\.id) }
    }

    /// Whether every listed match is open. False for an empty list, so the
    /// control offers to open rather than to close nothing.
    var allMatchesOpen: Bool {
        let ids = folderMatches.map(\.id) + duplicates.map(\.id)
        return !ids.isEmpty && ids.allSatisfy(openMatches.contains)
    }

    /// Opens every listed match, or closes every one.
    func setAllMatchesOpen(_ open: Bool) {
        openMatches = open ? Set(folderMatches.map(\.id) + duplicates.map(\.id)) : []
    }

    /// Dropped when the tree underneath is replaced.
    ///
    /// Every row here is a set of node ids, and node ids mean nothing across
    /// two scans: the same index is a different file. Leaving the rows standing
    /// left the Copies tab offering, tickable, a list computed from a disk the
    /// app was no longer looking at — and `matchGroups` *was* cleared, so the
    /// "this would remove the last copy" guard no longer recognised the rows it
    /// was guarding.
    func clear() {
        task?.cancel()
        walking = false
        shown = nil
        cancelAllVerifications()
        summary = nil
        largeFiles = []
        duplicates = []
        folderMatches = []
        reclaimable = 0
        matchGroups = []
        openMatches = []
        summarizing = false
        stale = false
        progress = nil
    }

    // MARK: - Across a compaction

    /// The tree was compacted: the rows on screen, renumbered, and the walk
    /// in flight dropped.
    ///
    /// A walk that began before the compaction answers in the old numbering,
    /// so it is cancelled and its result is never applied; the caller asks
    /// again. A row whose files are no longer all in the tree loses them, and
    /// a set left with one member goes, as in `forget`. A match is keyed by
    /// the set of its ids, so every key moves to the key of its renumbered
    /// set — which is the key the next report computes for it — and what
    /// hangs off a key moves with it: whether the match is open, and a
    /// verdict already reached. A check still reading is stopped and its row
    /// goes back to unchecked: what it read is not carried across.
    ///
    /// Returns whether a walk was in flight.
    @discardableResult
    func remap(_ compaction: LiveTree.Compaction) -> Bool {
        let wasWalking = walking
        task?.cancel()
        task = nil
        walking = false
        if wasWalking {
            summarizing = false
            progress = nil
        }
        if let asked = shown {
            shown = compaction.map(asked.root).map {
                (tree: asked.tree, root: $0, physical: asked.physical, duplicates: asked.duplicates)
            }
        }
        summary?.largestFiles = compaction.map(summary?.largestFiles ?? [])
        largeFiles = largeFiles.compactMap { file in
            compaction.map(file.id).map {
                LargeFile(id: $0, name: file.name, path: file.path, bytes: file.bytes,
                          category: file.category, modified: file.modified)
            }
        }

        var moved: [Int64: Int64] = [:]
        func carried(_ copies: [PathRef], key: Int64) -> (copies: [PathRef], key: Int64)? {
            let left = copies.compactMap { copy in compaction.map(copy.id).map { PathRef(id: $0, path: copy.path) } }
            guard left.count > 1 else { return nil }
            let renamed = matchKey(left.map(\.id))
            // Only a set that came through whole is the same match.
            if left.count == copies.count { moved[key] = renamed }
            return (left, renamed)
        }
        folderMatches = folderMatches.compactMap { entry in
            guard let (left, key) = carried(entry.copies, key: entry.id) else { return nil }
            return FolderEntry(id: key, name: entry.name, bytes: entry.bytes,
                               reclaimable: entry.reclaimable, exact: entry.exact,
                               sharedItems: entry.sharedItems, comparedItems: entry.comparedItems,
                               readBytes: entry.readBytes, copies: left, cloned: entry.cloned)
        }
        duplicates = duplicates.compactMap { entry in
            guard let (left, key) = carried(entry.copies, key: entry.id) else { return nil }
            return DuplicateEntry(id: key, name: entry.name, bytes: entry.bytes,
                                  reclaimable: entry.reclaimable, readBytes: entry.readBytes,
                                  copies: left)
        }
        matchGroups = folderMatches.map { $0.copies.map(\.id) } + duplicates.map { $0.copies.map(\.id) }

        openMatches = Set(openMatches.compactMap { moved[$0] })
        for token in verifyTokens.values { token.cancel() }
        let running = Set(verifyTokens.keys)
        verifyTokens.removeAll()
        verifications = Dictionary(
            verifications.compactMap { key, status in
                guard !running.contains(key), status.outcome != nil || status.changed,
                      let to = moved[key] else { return nil }
                return (to, status)
            },
            uniquingKeysWith: { first, _ in first })
        verifyPrints = Dictionary(
            verifyPrints.compactMap { key, check in
                guard !running.contains(key), let to = moved[key] else { return nil }
                return (to, (nodes: compaction.map(check.nodes), print: check.print))
            },
            uniquingKeysWith: { first, _ in first })
        return wasWalking
    }

    /// True while a content check is reading.
    var verifying: Bool { !verifyTokens.isEmpty }

    // MARK: - Deep verification

    /// Reads every file in the match and compares the contents, which is the
    /// only way to answer "are these really the same". Off by default because
    /// it costs the bytes; the button says how many before you press it.
    func verifyMatch(id: Int64, nodes: [Int32], tree: LiveTree) {
        guard verifications[id]?.running != true else { return }
        // Planned and fingerprinted under one lock, so the print describes
        // exactly the files the plan is about to read.
        let (plan, print) = tree.withStore {
            (DeepVerify.plan(store: $0, nodes: nodes), Self.fingerprint($0, nodes))
        }
        let token = CancelToken()
        verifyTokens[id] = token
        verifyPrints[id] = (nodes, print)
        verifications[id] = VerifyStatus(read: 0, total: plan.bytes)

        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) { () -> VerifyOutcome in
                DeepVerify.run(plan, cancel: token) { read in
                    Task { @MainActor [weak self] in
                        guard self?.verifications[id]?.running == true else { return }
                        self?.verifications[id]?.read = read
                    }
                }
            }.value
            // Only while this run is still the one the row is waiting for.
            // A check dropped because its files changed, or replaced by a
            // second press, must not have its answer written over the row.
            guard let self, self.verifyTokens[id] === token else { return }
            self.verifyTokens[id] = nil
            self.verifications[id]?.read = plan.bytes
            self.verifications[id]?.outcome = outcome
        }
    }

    // MARK: - Which verdicts outlive a refresh

    /// What each check was made against: the match's nodes, and a print of
    /// every file under them as the tree knew it when the check began.
    private var verifyPrints: [Int64: (nodes: [Int32], print: UInt64)] = [:]

    /// A print of everything under these nodes: how many files and folders,
    /// and each one's length and modification date.
    ///
    /// This is what lets a verdict outlive a report refresh. The report
    /// refreshes because something on the disk moved, and nearly always that
    /// something is elsewhere; dropping every verdict each time cancelled a
    /// forty-gigabyte check because a log file grew. Dropping none would be
    /// worse: a copy rewritten at the same length stays in the same match,
    /// and "identical" would go on standing beside two files that no longer
    /// are. So a verdict stays exactly as long as this print does.
    ///
    /// Length and date are what the Trash step itself checks before acting,
    /// so this accepts no change that step would not. Sums rather than a
    /// running hash, and no node ids: a relist may renumber or reorder
    /// children that did not change, and that must not read as a change.
    nonisolated static func fingerprint(_ store: NodeStore, _ nodes: [Int32]) -> UInt64 {
        var sum: UInt64 = 0
        var count: UInt64 = 0
        // A starting node inside a folder that went to the Trash is gone,
        // though only the folder carries the mark. Below a live start, a
        // node's own mark is enough: its parent was checked on the way down.
        var stack = nodes.filter { $0 >= 0 && $0 < Int32(store.count) && !store.isGone($0) }
        while let node = stack.popLast() {
            guard node >= 0, node < Int32(store.count),
                  !store.flagSet(node).contains(.removed) else { continue }
            count &+= 1
            var piece = UInt64(bitPattern: Int64(store.mtime[Int(node)])) &* 0x9E37_79B9_7F4A_7C15
            if store.isDirectory(node) {
                stack.append(contentsOf: store.children(node))
            } else {
                piece ^= UInt64(bitPattern: store.totalLogical[Int(node)]) &* 0xC2B2_AE3D_27D4_EB4F
            }
            sum &+= piece ^ (piece >> 29)
        }
        return sum ^ (count &* 0x1656_67B1_9E37_79F9)
    }

    nonisolated static func fingerprints(
        _ tree: LiveTree, _ checks: [Int64: (nodes: [Int32], print: UInt64)]) -> [Int64: UInt64] {
        guard !checks.isEmpty else { return [:] }
        return tree.withStore { store in checks.mapValues { fingerprint(store, $0.nodes) } }
    }

    /// After a report has landed: every check that began before it is either
    /// still about the same files, or is dropped.
    ///
    /// Only the checks handed in are judged. One started while the report was
    /// being worked out has a print newer than this report and waits for the
    /// next.
    private func settleChecks(_ checks: [Int64: (nodes: [Int32], print: UInt64)],
                              now: [Int64: UInt64]) {
        let listed = Set(folderMatches.map(\.id)).union(duplicates.map(\.id))
        for (id, check) in checks where verifyPrints[id]?.print == check.print {
            if !listed.contains(id) {
                // No longer a match at all, so there is no row to speak on.
                verifyTokens[id]?.cancel()
                verifyTokens[id] = nil
                verifyPrints[id] = nil
                verifications[id] = nil
            } else if now[id] != check.print {
                // Still listed, and not the files that were checked. The row
                // says so rather than going back to looking unchecked.
                verifyTokens[id]?.cancel()
                verifyTokens[id] = nil
                verifyPrints[id] = nil
                verifications[id] = VerifyStatus(changed: true)
            }
        }
    }

    func cancelVerify(id: Int64) {
        verifyTokens[id]?.cancel()
        verifyTokens[id] = nil
    }

    func cancelAllVerifications() {
        for token in verifyTokens.values { token.cancel() }
        verifyTokens.removeAll()
        verifyPrints.removeAll()
        verifications.removeAll()
    }

    // MARK: - The walk itself

    /// Duplicate detection is a second walk, so it only runs for the panel that
    /// shows it rather than on every report refresh.
    nonisolated static func report(tree: LiveTree, root: Int32, physical: Bool,
                                   includeDuplicates: Bool,
                                   cache: SignatureCache, revision: Int,
                                   onProgress: MatchProgress.Report? = nil) -> ReportData {
        // One lock acquisition: the store must not escape it.
        tree.withStore { store -> ReportData in
            // A folder named before a compaction is some other row now. The
            // load that asked is cancelled; this only keeps it from reading.
            guard root >= 0, root < Int32(store.count) else {
                return ReportData(summary: SubtreeSummary(), largest: [], duplicates: [], folders: [])
            }
            let summary = Aggregate.summarize(store: store, root: root, usePhysicalSize: physical)
            let files = summary.largestFiles.map { id -> LargeFile in
                let name = store.name(id)
                return LargeFile(
                    id: id, name: name, path: store.path(id),
                    bytes: physical ? store.totalPhysical[Int(id)] : store.totalLogical[Int(id)],
                    category: Categorizer.of(name: name, isDirectory: false),
                    modified: Date(timeIntervalSince1970: TimeInterval(store.mtime[Int(id)])))
            }
            guard includeDuplicates else {
                return ReportData(summary: summary, largest: files, duplicates: [], folders: [])
            }
            let matches = FolderMatches.find(store: store, root: root,
                                             precomputed: cache.signatures(for: store,
                                                                          revision: revision,
                                                                          onProgress: onProgress),
                                             onProgress: onProgress)
            let folders = matches.map { match in
                FolderEntry(id: matchKey(match.nodes), name: store.name(match.nodes[0]),
                            bytes: match.bytes, reclaimable: match.reclaimable,
                            exact: match.exact, sharedItems: match.sharedItems,
                            comparedItems: match.comparedItems,
                            readBytes: match.nodes.reduce(0) { $0 + store.totalPhysical[Int($1)] },
                            copies: match.nodes.map { PathRef(id: $0, path: store.path($0)) },
                            cloned: match.cloned)
            }
            let found = Duplicates.find(store: store, root: root,
                                        insideMatched: matches,
                                        onProgress: onProgress)
            let reclaimable = Duplicates.reclaimable(store: store, folders: matches, files: found)
            let groups = found.map { group in
                DuplicateEntry(id: matchKey(group.nodes), name: group.name, bytes: group.bytes,
                               reclaimable: group.reclaimable,
                               readBytes: group.bytes * Int64(group.nodes.count),
                               copies: group.nodes
                                   .map { PathRef(id: $0, path: store.path($0)) }
                                   .sorted { $0.path < $1.path })
            }
            return ReportData(summary: summary, largest: files, duplicates: groups,
                              folders: folders, reclaimable: reclaimable)
        }
    }
}
