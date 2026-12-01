import Combine
import DiskMapCore
import SwiftUI

/// *Everything at once* — the flat table, as state rather than as a screen.
///
/// It holds what the user picked, and turns that into the `FileFilter` the
/// index can answer. The translation lives here rather than in the view because
/// a band like "older than a year" is a decision about what people mean, not a
/// detail of how it is drawn — and because the offscreen renderer has to be
/// able to set it without going through a menu.
@MainActor
final class FilesModule: ObservableObject {
    /// Presets rather than a number to type. A field wanting bytes is a field
    /// wanting to be got wrong, and these are the sizes people actually ask
    /// about when they are looking for space.
    enum SizeBand: String, CaseIterable, Identifiable {
        case any, tiny, mb1, mb10, mb100, gb1
        var id: String { rawValue }

        /// Inclusive bounds in bytes; 0 means unbounded on that side.
        var bounds: (min: Int64, max: Int64) {
            switch self {
            case .any:   (0, 0)
            case .tiny:  (0, 1 << 20)
            case .mb1:   (1 << 20, 0)
            case .mb10:  (10 << 20, 0)
            case .mb100: (100 << 20, 0)
            case .gb1:   (1 << 30, 0)
            }
        }

        var key: L10n.K {
            switch self {
            case .any: .anySize;    case .tiny: .underOneMB
            case .mb1: .atLeast1MB; case .mb10: .atLeast10MB
            case .mb100: .atLeast100MB; case .gb1: .atLeast1GB
            }
        }
    }

    /// The same idea for dates, and in both directions: "what did I touch this
    /// week" and "what have I not touched in two years" are both questions
    /// somebody clearing space has.
    enum TimeBand: String, CaseIterable, Identifiable {
        case any, week, month, year, overAYear, overTwoYears
        var id: String { rawValue }

        /// Days from now. `recent` counts back from today; `stale` counts the
        /// other way, everything older than that.
        var days: (recent: Double?, stale: Double?) {
            switch self {
            case .any:          (nil, nil)
            case .week:         (7, nil)
            case .month:        (30, nil)
            case .year:         (365, nil)
            case .overAYear:    (nil, 365)
            case .overTwoYears: (nil, 730)
            }
        }

        var key: L10n.K {
            switch self {
            case .any: .anyTime;        case .week: .lastWeek
            case .month: .lastMonth;    case .year: .lastYear
            case .overAYear: .olderThanAYear; case .overTwoYears: .olderThanTwoYears
            }
        }
    }

    @Published private(set) var page = FileTablePage()
    @Published private(set) var loading = false

    @Published var sort: FileSort = .size
    @Published var ascending = false

    @Published var text = ""
    @Published var categories: Set<FileCategory> = []

    /// A question about what is *inside* files, answered by the index in one
    /// query rather than by opening anything. Kept apart from the filters above
    /// because those cost a pass over memory and this costs a query — and
    /// because it is the one filter that can be unanswerable.
    @Published private(set) var question: ContentQuestion = .any
    @Published private(set) var contentAnswer: ContentMatches?
    @Published private(set) var askingIndex = false
    /// The index had nothing to say about these roots at all, which is a
    /// different answer from "nothing matched" and has to read differently.
    @Published private(set) var indexUnavailable = false
    /// The index did not answer before the deadline — busy, usually. A third
    /// answer, different from both of the above: nothing is known either way.
    @Published private(set) var indexDidNotAnswer = false
    private var queryTask: Task<Void, Never>?
    /// The question in flight, withdrawn when another replaces it. Cancelling
    /// the task alone does not reach the detached wait for the index.
    private var queryCancel: CancelToken?

    /// How long the table waits for the index, and what asks it. Settable so
    /// a test can stand in for an index that does not answer.
    var indexDeadline = SpotlightQuery.defaultDeadline
    var indexRunner: SpotlightQuery.Runner = { SpotlightQuery.paths(matching: $0, under: $1, limit: $2) }
    var indexProbe: @Sendable (_ root: String, _ cancel: CancelToken) -> Bool? = {
        SpotlightQuery.isIndexed($0, cancel: $1)
    }

    /// True while the question has been asked and the answer has not arrived.
    /// The table shows nothing rather than showing everything, since everything
    /// is what an unfiltered table looks like.
    var waitingForTheIndex: Bool {
        question != .any && contentAnswer == nil && !indexDidNotAnswer
    }

    @Published var sizeBand: SizeBand = .any
    @Published var timeBand: TimeBand = .any
    @Published var includeFolders = false

    /// How many rows are asked for. It grows on request rather than standing as
    /// a ceiling: a list that stops at a thousand and offers no way past it is
    /// a truncation pretending to be an answer.
    @Published private(set) var limit = pageSize
    static let pageSize = 500

    private var task: Task<Void, Never>?

    var isFiltered: Bool {
        !text.isEmpty || !categories.isEmpty || sizeBand != .any || timeBand != .any
            || question != .any
    }

    /// Asks the index, then reloads against the answer.
    ///
    /// The query runs once per question rather than once per keystroke: it is
    /// seconds of somebody else's work, and the answer does not change while
    /// the other filters are being adjusted.
    ///
    /// The wait has a deadline and ends when the question changes. A busy
    /// index used to keep "Asking Spotlight…" on screen for minutes with no
    /// way out but to pick another question, and the query went on holding a
    /// thread after that.
    func ask(_ question: ContentQuestion, roots: [String], in tree: LiveTree?) {
        queryTask?.cancel()
        queryCancel?.cancel()
        queryCancel = nil
        self.question = question
        contentAnswer = nil
        indexUnavailable = false
        indexDidNotAnswer = false
        guard let predicate = question.predicate() else {
            askingIndex = false
            return reset(in: tree)
        }
        askingIndex = true
        let token = CancelToken()
        queryCancel = token
        let (deadline, runner, probe) = (indexDeadline, indexRunner, indexProbe)
        queryTask = Task { [weak self] in
            let answer = await Task.detached(priority: .userInitiated) {
                SpotlightQuery.ask(predicate, under: roots, deadline: deadline, cancel: token,
                                   runner: runner)
            }.value
            guard !Task.isCancelled, let self, self.question == question else { return }
            let found: [String]
            switch answer {
            case .cancelled:
                return
            case .noAnswer:
                self.askingIndex = false
                self.indexDidNotAnswer = true
                self.page = FileTablePage()
                self.loading = false
                return
            case .matched(let paths):
                found = paths
            }
            // Only worth asking when nothing came back: a non-empty answer is
            // proof enough that the index is there. A probe the index does not
            // answer in time claims nothing either way.
            let unavailable = found.isEmpty
                ? await Task.detached { roots.contains { probe($0, token) == false } }.value
                : false
            guard !Task.isCancelled, self.question == question else { return }
            self.contentAnswer = ContentMatches(paths: found, token: question.rawValue)
            self.indexUnavailable = unavailable
            self.askingIndex = false
            self.reset(in: tree)
        }
    }

    /// What the index is asked for. Recomputed rather than stored, so a band
    /// like "last week" means the week ending now and not the week that was
    /// current when the menu was opened.
    var filter: FileFilter {
        var out = FileFilter()
        out.text = text.trimmingCharacters(in: .whitespaces)
        out.categories = categories
        out.includeFolders = includeFolders
        out.content = contentAnswer
        (out.minBytes, out.maxBytes) = sizeBand.bounds
        let now = Date().timeIntervalSince1970
        let (recent, stale) = timeBand.days
        if let recent { out.modifiedAfter = Int32(now - recent * 86_400) }
        if let stale { out.modifiedBefore = Int32(now - stale * 86_400) }
        return out
    }

    /// Clicking the column that is already sorted reverses it; clicking another
    /// one starts it the way that column is usually read — names from A, sizes
    /// and dates from the top, since nobody opens a disk analyser to find their
    /// smallest file.
    func sortBy(_ key: FileSort, in tree: LiveTree?) {
        if sort == key {
            ascending.toggle()
        } else {
            sort = key
            ascending = key == .name
        }
        reset(in: tree)
    }

    /// Back to the first page. Any change to what is being asked for invalidates
    /// the rows already fetched, so growing the list past them would be growing
    /// it past rows that are no longer in the answer.
    func reset(in tree: LiveTree?) {
        limit = Self.pageSize
        reload(in: tree)
    }

    func showMore(in tree: LiveTree?) {
        limit += Self.pageSize
        reload(in: tree)
    }

    func reload(in tree: LiveTree?) {
        guard let tree else { return clear() }
        // Reloading now would show the whole tree, which is what no filter at
        // all looks like. Better to show nothing and say why.
        // Nor when the index did not answer: an unfiltered table is what no
        // question looks like, not what an unanswered one does.
        guard !waitingForTheIndex, !indexDidNotAnswer else { return }
        loading = true
        let filter = self.filter
        let (sort, ascending, limit) = (self.sort, self.ascending, self.limit)
        task?.cancel()
        task = Task { [weak self] in
            // A pass over ten million nodes costs a tenth of a second, which is
            // fine once and wasteful on every keystroke. Waiting for the typing
            // to settle is cheaper than cancelling work already started — the
            // same reason the search debounces.
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let outcome = await Task.detached(priority: .userInitiated) {
                tree.withStore {
                    FileTable.page(store: $0, filter: filter, sort: sort,
                                   ascending: ascending, limit: limit)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.page = outcome
            self.loading = false
        }
    }

    /// The tree was compacted: the rows renumbered, the load in flight
    /// dropped (its rows are in the old numbering). Returns whether one was.
    @discardableResult
    func remap(_ compaction: LiveTree.Compaction) -> Bool {
        let wasLoading = task != nil && loading
        task?.cancel()
        task = nil
        if wasLoading { loading = false }
        page.rows = page.rows.compactMap { row in
            compaction.map(row.node).map { node in
                var moved = row
                moved.node = node
                return moved
            }
        }
        return wasLoading
    }

    /// The offscreen renderer has no async phase, so it fills the table in one
    /// call rather than starting a task and drawing an empty screen.
    func reloadSynchronously(in tree: LiveTree) {
        page = tree.withStore {
            FileTable.page(store: $0, filter: filter, sort: sort,
                           ascending: ascending, limit: limit)
        }
        loading = false
    }

    /// The rows go and the question stays.
    ///
    /// A rescan is not a new scan: what was being asked is still what is being
    /// asked, and re-typing a filter because the disk was measured again would
    /// be the tool forgetting what it was doing. The rows themselves cannot
    /// stay — each one names a node, and node ids do not survive a scan.
    ///
    /// The content answer does survive, because it is a set of paths rather
    /// than of nodes, and the paths are still the paths.
    func dropRows() {
        task?.cancel()
        page = FileTablePage()
        loading = false
        limit = Self.pageSize
    }

    /// Dropped when the tree underneath is replaced: a row names a node, and
    /// nodes from a previous scan mean nothing to this one.
    func clear() {
        task?.cancel()
        queryTask?.cancel()
        queryCancel?.cancel()
        queryCancel = nil
        question = .any
        contentAnswer = nil
        askingIndex = false
        indexUnavailable = false
        indexDidNotAnswer = false
        page = FileTablePage()
        loading = false
        limit = Self.pageSize
    }
}

extension ContentQuestion {
    var key: L10n.K {
        switch self {
        case .any: .anyContent
        case .largePictures: .largePictures
        case .longRecordings: .longRecordings
        case .screenshots: .screenshots
        case .olderThanFiveYears: .olderThanFiveYears
        }
    }
}
