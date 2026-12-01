import Combine
import DiskMapCore
import SwiftUI

/// *Where the easy space is* — the module, separated from the screen it is
/// shown on.
///
/// Second of the extractions the redesign plan lists, and the first of a
/// module rather than of the scan. It is deliberately the one behind the
/// loudest complaint: this is today a sheet sized by its presenter, and it
/// becomes a tab. Nothing about finding the space cares which of those it is,
/// so that knowledge moves out first and the presentation question is left
/// alone until there is somewhere for a tab to go.
///
/// What it does *not* take: the tree, the signature cache and the never-touch
/// list. All three are shared with the other modules and belong to the session
/// rather than to this, so they arrive as arguments until the session is ready
/// to hold them. Passing them keeps this object honest about what it owns.
@MainActor
final class SpaceModule: ObservableObject {
    @Published private(set) var suggestions: [CleanupSuggestion] = []
    @Published private(set) var loading = false

    /// The suggestions on screen were worked out for another folder, and the
    /// ones for this folder are on their way. They stay up, dimmed, instead of
    /// the list going blank — but every one of them is a proposal to remove
    /// something, so a stale one cannot be opened for review.
    @Published private(set) var stale = false

    /// What the suggestions on screen answer: which tree, which folder.
    private var shown: (tree: ObjectIdentifier, root: Int32)?

    /// Which of the three passes is running. Same reason as on the copies
    /// screen: this is the slowest thing in the app and a spinner alone does
    /// not distinguish work from a hang.
    @Published private(set) var progress: MatchProgress?
    /// Not published: read when a search starts, never while one is on screen.
    var thresholds = Cleanup.Thresholds()

    /// The pass in flight. This one is the most expensive in the app — a
    /// signature per folder, then the duplicate pass, then the rules — and a
    /// tree that keeps moving must not start a second before the first is done.
    private var task: Task<Void, Never>?

    /// Computed when asked for rather than kept up to date: it needs the match
    /// passes, and nobody wants to pay for those while browsing.
    ///
    /// `quiet` keeps the suggestions on screen while the new ones are worked
    /// out: the tree moved, nobody asked again. `withCopies` is false for a
    /// scan that was stopped early, where a folder nobody reached looks empty
    /// and two of those would be offered as copies of each other.
    func load(tree: LiveTree, root: Int32, cache: SignatureCache, excluding: [String],
              quiet: Bool = false, withCopies: Bool = true) {
        let silent = quiet && !suggestions.isEmpty
        let asking = (tree: ObjectIdentifier(tree), root: root)
        if !silent {
            loading = true
            progress = MatchProgress(phase: .signing, done: 0, total: 0)
        }
        // Judged on every load, quiet or not: a quiet reload for a folder the
        // rows were not made for is still a different question.
        stale = !suggestions.isEmpty
            && shown.map { $0.tree != asking.tree || $0.root != root } ?? true
        // Pages asked for belong to the list they were asked of.
        if shown.map({ $0.tree != asking.tree || $0.root != root }) ?? true {
            thresholds.extraItems = [:]
        }
        let revision = tree.changeCount
        let thresholds = self.thresholds
        task?.cancel()
        task = Task { [weak self] in
            let report: MatchProgress.Report = { [weak self] step in
                Task { @MainActor in
                    guard self?.loading == true else { return }
                    self?.progress = step
                }
            }
            let found = await Task.detached(priority: .userInitiated) {
                Self.compute(tree: tree, root: root, cache: cache, revision: revision,
                             thresholds: thresholds, excluding: excluding,
                             withCopies: withCopies, onProgress: report)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.suggestions = found
            self.shown = asking
            self.loading = false
            self.stale = false
            self.progress = nil
        }
    }

    /// The offscreen renderer has no async phase, so it fills the module in one
    /// call rather than starting a task and drawing an empty screen. Same
    /// reason `refreshSummarySync` exists.
    func loadSynchronously(tree: LiveTree, root: Int32,
                           cache: SignatureCache, excluding: [String] = []) {
        task?.cancel()
        suggestions = Self.compute(tree: tree, root: root, cache: cache,
                                   revision: tree.changeCount, thresholds: thresholds,
                                   excluding: excluding)
        shown = (ObjectIdentifier(tree), root)
        loading = false
        stale = false
    }

    /// One more page of what a suggestion's cap left out.
    ///
    /// Remembered in the thresholds, so the refresh that follows the next
    /// change on the disk keeps the longer list rather than folding it back.
    func showMore(of kind: CleanupSuggestion.Kind, tree: LiveTree) {
        guard !stale, let index = suggestions.firstIndex(where: { $0.kind == kind }),
              suggestions[index].omitted > 0 else { return }
        let page = thresholds.maxItems
        thresholds.extraItems[kind, default: 0] += page
        let current = suggestions[index]
        suggestions[index] = tree.withStore { Cleanup.extend(current, by: page, store: $0) }
    }

    /// Dropped when the tree underneath them is replaced: a suggestion names
    /// nodes, and nodes from a previous scan mean nothing to this one.
    func clear() {
        task?.cancel()
        suggestions = []
        shown = nil
        loading = false
        stale = false
        progress = nil
    }

    nonisolated static func compute(tree: LiveTree, root: Int32,
                                    cache: SignatureCache, revision: Int,
                                    thresholds: Cleanup.Thresholds,
                                    excluding: [String] = [],
                                    withCopies: Bool = true,
                                    onProgress: MatchProgress.Report? = nil) -> [CleanupSuggestion] {
        tree.withStore { store in
            guard withCopies else {
                return Cleanup.suggest(store: store, root: root, folderCopies: [], fileCopies: [],
                                       thresholds: thresholds, excluding: excluding)
            }
            let folders = FolderMatches.find(store: store, root: root,
                                             precomputed: cache.signatures(for: store,
                                                                           revision: revision,
                                                                           onProgress: onProgress),
                                             onProgress: onProgress)
            let files = Duplicates.find(store: store, root: root, insideMatched: folders,
                                        onProgress: onProgress)
            return Cleanup.suggest(store: store, root: root,
                                   folderCopies: folders.map(\.nodes),
                                   fileCopies: files.map(\.nodes),
                                   thresholds: thresholds, excluding: excluding)
        }
    }
}
