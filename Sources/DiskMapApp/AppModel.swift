import AppKit
import Combine
import DiskMapCore
import SwiftUI
import UniformTypeIdentifiers

struct Row: Identifiable, Equatable {
    let id: Int32
    let name: String
    let physical: Int64
    let logical: Int64
    let isDirectory: Bool
    let category: FileCategory
    let fractionOfParent: Double
    let flags: NodeFlags
    let modified: Date
    /// Nesting level below the folder on screen. 0 is a direct child.
    let depth: Int
    let hasChildren: Bool
    let isExpanded: Bool
    /// Set on the synthetic trailing row standing in for a truncated level.
    let hiddenSiblings: Int
}

struct CellInfo: Sendable {
    var name: String
    var category: FileCategory
    var bytes: Int64
    var isDirectory: Bool
    var flags: NodeFlags
    var age: AgeBucket
}

enum Visualization: String, CaseIterable, Identifiable {
    case treemap, sunburst, icicle
    var id: String { rawValue }
    var key: L10n.K {
        switch self {
        case .treemap: .treemapView
        case .sunburst: .sunburstView
        case .icicle: .icicleView
        }
    }
    var symbol: String {
        switch self {
        case .treemap: "square.grid.2x2.fill"
        case .sunburst: "circle.circle"
        case .icicle: "chart.bar.doc.horizontal"
        }
    }
}

/// What the colours mean. Type answers "what kind of thing is this"; age
/// answers "how much of this have I not touched in years", which is usually
/// the more useful question when you are trying to free space.
enum ColourMode: String, CaseIterable, Identifiable {
    case type, age
    var id: String { rawValue }
    var key: L10n.K { self == .type ? .colourByType : .colourByAge }
    /// Beside the other toolbar pickers there is no room for a sentence,
    /// and the label above them already says what is being chosen.
    var shortKey: L10n.K { self == .type ? .colourTypeShort : .colourAgeShort }
}

enum PanelMode: String, CaseIterable, Identifiable {
    case contents, largest, types, duplicates
    var id: String { rawValue }
    var key: L10n.K {
        switch self {
        case .contents: .panelContents
        case .largest: .panelLargest
        case .types: .panelTypes
        case .duplicates: .panelDuplicates
        }
    }
}

/// Which rows of a folder comparison are on screen.
///
/// Two axes rather than one, because they are genuinely independent: a file can
/// hold the same bytes on both sides and still have been written more recently
/// on one of them. Folding them into a single list of states would make
/// "everything the left touched last" unaskable.
enum CompareFilter: String, CaseIterable, Identifiable {
    /// Everything except what matched. The default, because it is the question.
    case differences
    case all
    case identical, differs, onlyLeft, onlyRight, typeClash

    var id: String { rawValue }

    /// The kind this chip stands for, or nil for the two that span kinds.
    var kind: DiffKind? {
        switch self {
        case .differences, .all: nil
        case .identical: .identical
        case .differs: .differs
        case .onlyLeft: .onlyLeft
        case .onlyRight: .onlyRight
        case .typeClash: .typeClash
        }
    }

    var key: L10n.K {
        switch self {
        case .differences: .filterDifferences
        case .all: .filterAll
        case .identical: .diffIdentical
        case .differs: .diffDiffers
        case .onlyLeft: .diffOnlyLeft
        case .onlyRight: .diffOnlyRight
        case .typeClash: .diffClash
        }
    }

    /// Which kinds this chip wants. Matched against what a node's subtree
    /// holds rather than against the node's own kind, so a closed folder that
    /// could contain a match is never hidden — hiding it would make everything
    /// inside unreachable.
    var mask: DiffKindMask {
        switch self {
        case .all: .everything
        case .differences: DiffKindMask.everything.subtracting(.identical)
        case .identical: .identical
        case .differs: .differs
        case .onlyLeft: .onlyLeft
        case .onlyRight: .onlyRight
        case .typeClash: .typeClash
        }
    }
}

/// The other axis: which side was written last.
enum DateFilter: String, CaseIterable, Identifiable {
    case any, leftNewer, rightNewer, sameDate
    var id: String { rawValue }

    var key: L10n.K {
        switch self {
        case .any: .dateAny
        case .leftNewer: .dateLeftNewer
        case .rightNewer: .dateRightNewer
        case .sameDate: .dateSame
        }
    }

    /// An item present on one side only has no second date to be newer than,
    /// so every filter but `any` excludes it. That is the honest answer rather
    /// than an accident: "what did I touch more recently over there" is not a
    /// question about a file that only exists here.
    func accepts(_ tree: DiffTree, _ id: Int32) -> Bool {
        switch self {
        case .any: return true
        case .leftNewer: return tree.newerSide(id) == .left
        case .rightNewer: return tree.newerSide(id) == .right
        case .sameDate:
            let left = tree.modified(id, on: .left)
            return left > 0 && left == tree.modified(id, on: .right)
        }
    }
}

/// A laid-out picture. Its cells are node ids, so it belongs to the epoch of
/// the store it was laid out from: a picture from before a compaction names
/// other rows, and hit-testing it would put a context menu on another file.
protocol KeyedLayout: Sendable {
    var key: String { get }
    var epoch: Int { get }
}

struct SunburstLayout: KeyedLayout {
    var key: String
    var segments: [SunburstSegment]
    var info: [Int32: CellInfo]
    var epoch: Int = 0
}

struct IcicleLayout: KeyedLayout {
    var key: String
    var cells: [IcicleCell]
    var info: [Int32: CellInfo]
    var epoch: Int = 0
}

/// One entry of the largest-files report.
struct LargeFile: Identifiable {
    let id: Int32
    let name: String
    let path: String
    let bytes: Int64
    let category: FileCategory
    let modified: Date
}

struct TreemapLayout: KeyedLayout {
    var key: String
    var cells: [TreemapCell]
    var info: [Int32: CellInfo]
    /// The levels it was laid out to. A folder at this depth has contents
    /// that were not drawn, so it is painted and named like a file. Carried
    /// here rather than read from the setting, which can be a step ahead of
    /// the layout on screen while the next one is computed.
    var levels: Int = 6
    var epoch: Int = 0
}

/// Holds the most recent layout outside published state, so the Canvas can read
/// it during a draw without provoking another render pass.
final class LayoutStore<L: KeyedLayout>: @unchecked Sendable {
    private let lock = NSLock()
    private var current: L?
    func get(_ key: String) -> L? {
        lock.lock(); defer { lock.unlock() }
        return current?.key == key ? current : nil
    }
    func any() -> L? { lock.lock(); defer { lock.unlock() }; return current }
    func set(_ layout: L) { lock.lock(); current = layout; lock.unlock() }
    func clear() { lock.lock(); current = nil; lock.unlock() }
}

struct PathRef: Identifiable { let id: Int32; let path: String }

/// A match is identified by the set of things it matches, not by any one of
/// them: the same folder can appear in several matches.
///
/// A set, so the order the ids arrive in does not matter. That is what lets a
/// key carried through a compaction's remap equal the key the next report
/// computes, whichever order its pass happens to list the copies in.
func matchKey(_ nodes: [Int32]) -> Int64 {
    nodes.sorted().reduce(Int64(bitPattern: 0xcbf2_9ce4_8422_2325)) {
        ($0 ^ Int64($1)) &* 0x100_0000_01b3
    }
}

/// One group of files that share a name and a byte length. See `Duplicates`
/// for why that is a candidate rather than a proven copy.
struct DuplicateEntry: Identifiable {
    let id: Int64
    let name: String
    let bytes: Int64
    let reclaimable: Int64
    /// What verifying this match would read, so the button can say the price
    /// without the view searching for it on every row it draws.
    let readBytes: Int64
    let copies: [PathRef]
}

/// One set of folders holding the same thing. See `FolderMatches`.
struct FolderEntry: Identifiable {
    let id: Int64
    let name: String
    let bytes: Int64
    let reclaimable: Int64
    let exact: Bool
    let sharedItems: Int
    let comparedItems: Int
    /// What verifying this match would read, so the button can say the price.
    let readBytes: Int64
    let copies: [PathRef]
    /// Bytes of one copy that are APFS clones: on disk once however many
    /// copies there are, and so no part of what removing the extras frees.
    var cloned: Int64 = 0
}

/// Progress and verdict of a content check, keyed by the match it belongs to.
struct VerifyStatus {
    var read: Int64 = 0
    var total: Int64 = 0
    var outcome: VerifyOutcome?
    /// Something in the match changed after the check began, so whatever the
    /// check said — or was about to say — is no longer about these files.
    var changed = false
    var running: Bool { outcome == nil && !changed }
}

/// The folder hashes cover the whole tree and only change when the tree does,
/// so browsing with the panel open should not pay for them again each time.
///
/// The key is the tree's revision, and a hash is not purely a function of the
/// tree: a symlink contributes where it points, which is read from disk. That
/// holds together only because the revision moves whenever a relist writes
/// anything — including a date with no size behind it, which is all a
/// re-pointed link leaves in the store. The cache is exactly as fresh as the
/// tree, never fresher.
final class SignatureCache: @unchecked Sendable {
    private let lock = NSLock()
    private var revision = -1
    private var values: [UInt64] = []

    func signatures(for store: NodeStore, revision: Int,
                    onProgress: MatchProgress.Report? = nil) -> [UInt64] {
        lock.lock(); defer { lock.unlock() }
        if self.revision == revision, values.count == store.count { return values }
        values = FolderMatches.signatures(store, onProgress: onProgress)
        self.revision = revision
        return values
    }
}

/// Everything the report panels show, produced by one walk of the subtree.
struct ReportData {
    var summary: SubtreeSummary
    var largest: [LargeFile]
    var duplicates: [DuplicateEntry]
    var folders: [FolderEntry]
    var reclaimable: Int64 = 0
}

struct ItemInfo: Equatable {
    var node: Int32
    var name: String
    var path: String
    var physical: Int64
    var logical: Int64
    var isDirectory: Bool
    var category: FileCategory
    var flags: NodeFlags
    var modified: Date
    var fractionOfVolume: Double
    var childCount: Int
}

/// A destructive action waiting for confirmation.
/// One trash operation, undone as a unit. Trashing forty copies and then
/// pressing undo forty times is not an undo.
struct TrashBatch: Identifiable {
    let id = UUID()
    let items: [TrashedItem]
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytesFreed } }
}

struct PendingTrash: Identifiable, Equatable {
    let id = UUID()
    var node: Int32
    var name: String
    var bytes: Int64
    var itemCount: Int
    var isDirectory: Bool
    /// What the sheet described, checked against the disk at the click.
    var length: Int64
    var modified: Int32
    /// Where it was, and which compaction of the tree `node` belongs to. A
    /// node id from another epoch names another row; the click is refused
    /// rather than acted on.
    var path: String = ""
    var epoch: Int = 0
}

enum Phase: Equatable {
    case idle
    case scanning(ScanProgressSnapshot)
    case ready
    case failed(String)
}

struct ScanProgressSnapshot: Equatable {
    var nodes: Int
    var directories: Int
    var bytes: Int64
    var path: String
    var fraction: Double?
}

@MainActor
final class AppModel: ObservableObject {
    /// The scan every module reads from, and the first piece of this object to
    /// stop being this object's private business. Its changes are re-emitted
    /// below as this object's own, so everything that reads `model.phase` and
    /// the rest through the forwarding properties keeps working unchanged.
    let session = ScanSession()
    private var sessionRelay: AnyCancellable?

    var phase: Phase {
        get { session.phase } set { session.phase = newValue }
    }
    var volumes: [VolumeInfo] {
        get { session.volumes } set { session.volumes = newValue }
    }
    var selectedVolumePath: String {
        get { session.selectedVolumePath } set { session.selectedVolumePath = newValue }
    }
    var scanTargets: [String] {
        get { session.scanTargets } set { session.scanTargets = newValue }
    }
    var rejectedRoots: [RejectedRoot] {
        get { session.rejectedRoots } set { session.rejectedRoots = newValue }
    }
    var rootsSpanVolumes: Bool {
        get { session.rootsSpanVolumes } set { session.rootsSpanVolumes = newValue }
    }
    var volume: VolumeInfo? {
        get { session.volume } set { session.volume = newValue }
    }
    var reconciliation: Reconciliation? {
        get { session.reconciliation } set { session.reconciliation = newValue }
    }
    var stats: ScanStats? {
        get { session.stats } set { session.stats = newValue }
    }

    /// Where the space went: the folder being looked at, the rows under it,
    /// the selection and the three layout caches. Re-emitted like the rest, so
    /// every view that reads `model.rows` did not have to be re-pointed for the
    /// move; a pane that only draws the map can observe this object directly.
    lazy var map = MapModule(session: session)
    private var mapRelay: AnyCancellable?

    var currentDirectory: Int32 {
        get { map.currentDirectory } set { map.currentDirectory = newValue }
    }
    var expanded: Set<Int32> {
        get { map.expanded } set { map.expanded = newValue }
    }
    var breadcrumb: [(id: Int32, name: String)] { map.breadcrumb }
    var rows: [Row] { map.rows }
    var selection: Int32? {
        get { map.selection } set { map.selection = newValue }
    }
    var selectedInfo: ItemInfo? {
        get { map.selectedInfo } set { map.selectedInfo = newValue }
    }
    var usePhysicalSize: Bool {
        get { map.usePhysicalSize } set { map.usePhysicalSize = newValue }
    }
    var filterText: String {
        get { map.filterText } set { map.filterText = newValue }
    }
    /// Which picture is in front, and which table.
    ///
    /// Both were stored choices and are now questions about the layout: there
    /// is no single current picture when three of them can be on screen at
    /// once. Kept in the old vocabulary because "show me the ring chart" is
    /// still a thing to say — from a menu, from the offscreen renderer, from a
    /// test — and it still means put that one in front.
    var visualization: Visualization {
        get { map.visiblePanes.compactMap(\.visualization).first ?? .treemap }
        set { showPane(PaneKind(newValue)) }
    }
    var colourMode: ColourMode {
        get { map.colourMode } set { map.colourMode = newValue }
    }
    var panel: PanelMode {
        get { map.visiblePanes.compactMap(\.panel).first ?? .contents }
        set { showPane(PaneKind(newValue)) }
    }

    // MARK: - Arranging the panes

    /// Every change to the layout goes through one of these, so a click on a
    /// tab and a choice in a menu cannot disagree, and so the one thing the
    /// layout does not know about — that a report has to be recomputed when a
    /// different pane comes forward — is decided in one place.
    func showPane(_ kind: PaneKind) {
        map.show(kind)
        refreshSummary()
    }

    func addPane(_ kind: PaneKind, to leaf: UUID) {
        map.dock.insert(kind, into: leaf, edge: nil)
        refreshSummary()
    }

    func closePane(_ kind: PaneKind) {
        map.dock.remove(kind)
        // Closing one pane brings another forward, and the one that comes
        // forward may need a report that has never been asked for — closing
        // Contents can leave Copies in front of an empty list.
        refreshSummary()
    }

    func movePane(_ kind: PaneKind, to leaf: UUID, edge: DockEdge?, at index: Int? = nil) {
        map.dock.move(kind, to: leaf, edge: edge, at: index)
        refreshSummary()
    }

    func setDockRatio(_ split: UUID, _ ratio: Double) {
        map.dock.setRatio(split, ratio)
    }

    // MARK: - Arranging the tools themselves

    func moveTool(_ tab: ModuleTab, to leaf: UUID, edge: DockEdge?, at index: Int? = nil) {
        tools.move(tab, to: leaf, edge: edge, at: index)
    }

    /// Adds a tool from a group's `+`, rather than from the home screen. Goes
    /// through `openTool` so the tool is told to fetch what it shows, then into
    /// the group that was asked for rather than wherever `add` would have put
    /// it.
    func addTool(_ tab: ModuleTab, to leaf: UUID) {
        openTool(tab)
        tools.move(tab, to: leaf, edge: nil)
    }

    func setToolRatio(_ split: UUID, _ ratio: Double) {
        tools.setRatio(split, ratio)
    }
    /// The row the list should bring into view. Cleared once it has.
    var scrollTo: Int32? {
        get { map.scrollTo } set { map.scrollTo = newValue }
    }
    var selectedContent: ContentProperties? { map.selectedContent }
    var revision: Int { map.revision }
    var layoutToken: Int { map.layoutToken }
    var layoutCache: LayoutStore<TreemapLayout> { map.layoutCache }
    var sunburstCache: LayoutStore<SunburstLayout> { map.sunburstCache }
    var icicleCache: LayoutStore<IcicleLayout> { map.icicleCache }

    func enter(_ node: Int32) { map.enter(node) }
    func goUp() { map.goUp() }
    func goBack() { map.goBack() }
    func goForward() { map.goForward() }
    var canGoBack: Bool { map.canGoBack }
    var canGoForward: Bool { map.canGoForward }
    func toggleExpanded(_ node: Int32) { map.toggleExpanded(node) }
    func select(_ node: Int32?) { map.select(node) }
    func rebuild() { map.rebuild() }
    func layoutKey(_ kind: Visualization, size: CGSize) -> String {
        map.layoutKey(kind, size: size)
    }
    func cachedLayout(for size: CGSize) -> TreemapLayout? { map.cachedLayout(for: size) }
    func cachedSunburst(for size: CGSize) -> SunburstLayout? { map.cachedSunburst(for: size) }
    func cachedIcicle(for size: CGSize) -> IcicleLayout? { map.cachedIcicle(for: size) }
    @discardableResult
    func computeLayoutSync(size: CGSize) -> TreemapLayout? { map.computeLayoutSync(size: size) }
    @discardableResult
    func computeSunburstSync(size: CGSize) -> SunburstLayout? { map.computeSunburstSync(size: size) }
    @discardableResult
    func computeIcicleSync(size: CGSize) -> IcicleLayout? { map.computeIcicleSync(size: size) }
    func relayout(_ kind: Visualization, size: CGSize) async {
        await map.relayout(kind, size: size)
    }

    /// The name to show for a node, which for a root is its disk.
    func displayName(_ raw: String) -> String { session.displayName(raw) }
    var rootLabel: String { session.rootLabel }

    var liveActive: Bool {
        get { session.liveActive } set { session.liveActive = newValue }
    }
    @Published var toast: String?
    @Published var undoStack: [TrashBatch] = []
    /// Explicitly ticked for a bulk action. Kept apart from `selection`, which
    /// is only what the eye is on — a highlight must never become a delete.
    @Published var checked: Set<Int32> = []
    /// The decisions on screen while the confirmation is open. Nil when it is
    /// closed; the sheet is driven by this rather than by a frozen plan, so
    /// what is about to happen can be changed while looking at it.
    @Published var reviewing: [ReviewGroup]?
    @Published private(set) var reviewPlan: TrashPlan?
    @Published private(set) var reviewRefusal: TrashRefusal?
    var suggestions: [CleanupSuggestion] { space.suggestions }
    // MARK: - Which tools are open

    /// How the window is divided between the tools that are open.
    ///
    /// The same algebra the map uses for its panes, one level up: drag a tool's
    /// tab onto the edge of another to put them side by side, onto the middle
    /// to make them tabs of one group. Home cannot be closed, so the window
    /// always has something in it.
    ///
    /// Not written to the preferences, unlike the map's. Which tools are open
    /// is a fact about the scan being worked on rather than a taste in layouts,
    /// and with two windows on two disks a shared one would have each of them
    /// rearranging the other.
    @Published var tools = ToolDock.standard

    /// Open tools, left to right, however they are arranged.
    var openTabs: [ModuleTab] { tools.panes }

    /// The tool most recently brought forward. Several are visible at once now,
    /// so this is "the one that was asked for", not "the only one on screen" —
    /// which is what every caller of it meant anyway.
    @Published var activeTab: ModuleTab = .home {
        didSet { tools.activate(activeTab) }
    }

    /// Opens a tool, or brings it forward if it is already open. Opening one no
    /// longer closes another, which is the entire reason these stopped being
    /// sheets.
    func open(_ tab: ModuleTab) {
        let wasClosed = !tools.contains(tab)
        if wasClosed { tools.add(tab) }
        activeTab = tab
        // The copy report is a second walk and only runs for whoever wants it,
        // so opening the tool is what asks for it.
        if wasClosed, tab == .duplicates { refreshSummary() }
    }

    func close(_ tab: ModuleTab) {
        guard tab.isClosable else { return }
        // Whatever the tool had running stops with it, rather than carrying on
        // against a screen nobody can see.
        switch tab {
        case .compare: compare.close()
        case .search: search.clear()
        case .files: files.clear()
        default: break
        }
        tools.remove(tab)
        if activeTab == tab { activeTab = openTabs.last ?? .home }
    }

    @Published var showCompareIgnore = false

    /// Comparing two folders. The only module that needs no scan, which is why
    /// it should open from a cold launch once there is somewhere to open it.
    lazy var compare = CompareModule(settings: compareSettings)
    private var compareRelay: AnyCancellable?

    typealias ComparePage = CompareModule.ComparePage
    typealias RowInclusion = CompareModule.RowInclusion

    var compareLeft: String {
        get { compare.compareLeft } set { compare.compareLeft = newValue }
    }
    var compareRight: String {
        get { compare.compareRight } set { compare.compareRight = newValue }
    }
    var folderComparison: FolderComparison? { compare.folderComparison }
    var comparing: Bool { compare.comparing }
    var compareRefusal: CompareRefusal? { compare.compareRefusal }
    var comparePage: ComparePage {
        get { compare.comparePage } set { compare.comparePage = newValue }
    }
    var compareFilter: CompareFilter {
        get { compare.compareFilter } set { compare.compareFilter = newValue }
    }
    var dateFilter: DateFilter {
        get { compare.dateFilter } set { compare.dateFilter = newValue }
    }
    var syncDirection: SyncDirection {
        get { compare.syncDirection } set { compare.syncDirection = newValue }
    }
    var syncPlan: SyncPlan? { compare.syncPlan }
    var syncOutcome: SyncOutcome? { compare.syncOutcome }
    var syncRunning: Bool { compare.syncRunning }
    var syncProgress: SyncProgress? { compare.syncProgress }
    var compareVerification: VerifyDifferences? { compare.compareVerification }
    var compareVerifying: Bool { compare.compareVerifying }
    var compareVerifyBytes: Int64 { compare.compareVerifyBytes }
    var compareRows: [Int32] { compare.compareRows }
    var compareRowsOmitted: Int { compare.compareRowsOmitted }
    func showMoreCompareRows() { compare.showMoreRows() }
    var compareExpanded: Set<Int32> { compare.compareExpanded }
    var compareSkipped: Set<Int> { compare.compareSkipped }

    /// Persisted across launches, and shared by every comparison rather than
    /// owned by one of them.
    let compareSettings = CompareSettings()
    private var compareSettingsRelay: AnyCancellable?

    var compareDateTolerance: Int {
        get { compareSettings.dateTolerance } set { compareSettings.dateTolerance = newValue }
    }
    var compareIgnore: [String] { compareSettings.ignore }
    var compareOptions: CompareOptions { compareSettings.options }
    var comparePairs: [(left: String, right: String)] { compareSettings.pairs }

    /// Adding or dropping a pattern changes what the answer on screen is, so
    /// the answer is worked out again rather than left standing as something
    /// the current settings would not produce. The settings object reports
    /// whether anything actually changed; deciding what to do about it is this
    /// object's business, not its.
    func addIgnorePattern(_ pattern: String) {
        if compareSettings.add(pattern), folderComparison != nil { compare.runComparison() }
    }

    func removeIgnorePattern(_ pattern: String) {
        if compareSettings.remove(pattern), folderComparison != nil { compare.runComparison() }
    }

    func resetIgnorePatterns() {
        compareSettings.reset()
        if folderComparison != nil { compare.runComparison() }
    }

    private func rememberPair(_ left: String, _ right: String) {
        compareSettings.remember(left, right)
    }
    private var compareCancel: CancelToken?
    private var compareGeneration = 0

    /// Finding one thing, and telling this scan apart from a stored one. Both
    /// re-emitted like the session, so their views did not have to be
    /// re-pointed for the move.
    let search = SearchModule()
    private var searchRelay: AnyCancellable?

    /// Every file at once, as a flat table. Re-emitted like the rest, so a view
    /// observing this object sees the table change without knowing there is a
    /// second object underneath.
    let files = FilesModule()
    private var filesRelay: AnyCancellable?
    var findText: String {
        get { search.text } set { search.text = newValue }
    }
    var findResults: [FoundItem] { search.results }
    var findTotal: Int { search.total }
    var findSearching: Bool { search.searching }

    // MARK: - The flat table

    /// Forwarded the way the comparison's settings are: a view binds to this
    /// object, and `$model.filesText` reaches the module without every screen
    /// having to know there is one.
    var filesText: String {
        get { files.text } set { files.text = newValue }
    }
    var filesKinds: Set<FileCategory> {
        get { files.categories } set { files.categories = newValue }
    }
    var filesSize: FilesModule.SizeBand {
        get { files.sizeBand } set { files.sizeBand = newValue }
    }
    var filesTime: FilesModule.TimeBand {
        get { files.timeBand } set { files.timeBand = newValue }
    }
    var filesShowFolders: Bool {
        get { files.includeFolders } set { files.includeFolders = newValue }
    }

    /// Asking about what is inside files, scoped to what was scanned: the index
    /// knows the whole disk, and an answer from outside the tree on screen is
    /// an answer to a question nobody asked.
    var filesQuestion: ContentQuestion {
        get { files.question }
        set { files.ask(newValue, roots: tree?.roots ?? [], in: tree) }
    }

    /// The same question again, after the index did not answer in time.
    func askTheIndexAgain() { files.ask(files.question, roots: tree?.roots ?? [], in: tree) }

    func reloadFiles() { files.reload(in: tree) }
    func resetFiles() { files.reset(in: tree) }
    func sortFiles(by key: FileSort) { files.sortBy(key, in: tree) }
    func showMoreFiles() { files.showMore(in: tree) }

    func clearFileFilters() {
        files.text = ""
        files.categories = []
        files.sizeBand = .any
        files.timeBand = .any
        files.includeFolders = false
        // Last, because it is the one that reloads by itself once the index
        // answers — and with `any` there is nothing to wait for.
        files.ask(.any, roots: tree?.roots ?? [], in: tree)
    }

    var suggestionsLoading: Bool { space.loading }
    /// The suggestions on screen are another folder's; see `SpaceModule.stale`.
    var suggestionsStale: Bool { space.stale }
    func showMoreSuggested(_ kind: CleanupSuggestion.Kind) {
        guard let tree else { return }
        space.showMore(of: kind, tree: tree)
    }
    var suggestionsProgress: MatchProgress? { space.progress }
    /// Sizes below which a suggestion is not worth making. A field rather than
    /// a constant so a fixture can exercise the screen without a gigabyte of
    /// files, and so it can become a preference later.
    /// Where the easy space is. Re-emitted like the session, so the sheet that
    /// reads `model.suggestions` did not have to be re-pointed for the move.
    let space = SpaceModule()
    private var spaceRelay: AnyCancellable?
    var cleanupThresholds: Cleanup.Thresholds {
        get { space.thresholds } set { space.thresholds = newValue }
    }
    /// Folders the app must never propose removing. Kept across launches,
    /// because "stop suggesting my Drive" is not a thing anyone wants to say
    /// twice. Deliberately not applied to the scan: excluding a folder from
    /// measurement would quietly make every total on screen wrong.
    @Published var excludedPaths: [String] = AppModel.loadExclusions() {
        didSet {
            UserDefaults.standard.set(excludedPaths, forKey: AppModel.exclusionsKey)
            if reviewing != nil { refreshReviewPlan() }
        }
    }
    @Published var showExclusions = false
    static let exclusionsKey = "excludedPaths"
    /// In the one spelling every check compares (`NeverTouch.form`), whatever
    /// an older version saved.
    static func loadExclusions() -> [String] {
        NeverTouch.forms(UserDefaults.standard.stringArray(forKey: exclusionsKey) ?? []).sorted()
    }

    /// Whatever spelling the path arrives in — a panel, a row in the tree,
    /// which on a startup-disk scan is the Data volume's — it is stored in the
    /// one every check compares.
    func exclude(_ rawPath: String) {
        let path = NeverTouch.form(rawPath)
        guard !excludedPaths.contains(path) else { return }
        excludedPaths.append(path)
        excludedPaths.sort()
        // Anything already ticked that the planner would now drop stops being
        // a target: what is under it, and a folder holding it.
        if let tree {
            let inside = tree.withStore { store in
                checked.filter { NeverTouch.touches(store.path($0), [path]) }
            }
            checked.subtract(inside)
        }
        Telemetry.record("exclusion.add", ["total": .int(Int64(excludedPaths.count))])
        if reviewing != nil { rebuildReview() }
    }

    func unexclude(_ path: String) {
        excludedPaths.removeAll { $0 == path }
    }

    func chooseExclusion() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.shared[.neverSuggest]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { exclude(url.path) }
    }
    /// Both settable so the offscreen renderer can point them at a fixture: a
    /// comparison screen that cannot be rendered is a screen nobody has checked.
    let changes = ChangesModule(snapshots: SnapshotStore())

    /// The module owns it. This was a stored property here with the module
    /// reading it once at construction, which made every assignment after
    /// launch a no-op.
    var snapshots: SnapshotStore {
        get { changes.snapshots }
        set { changes.snapshots = newValue }
    }
    private var changesRelay: AnyCancellable?
    /// What this scan looked like, kept so a comparison has a right-hand side
    /// without re-walking the tree.
    var currentDigest: DiskDigest? {
        get { changes.current } set { changes.current = newValue }
    }
    var history: [SnapshotStore.Entry] { changes.history }
    var comparison: DigestDiff? { changes.comparison }
    var comparingTo: String? { changes.comparingTo }
    /// The groups the open review is judged against — the panel's matches, or
    /// the ones a suggestion came from.
    private var reviewGroups: [[Int32]] = []
    /// The epoch of the tree the review plan's node ids belong to.
    private var reviewEpoch = 0
    /// The hand-made ticks, while a suggestion's own list is under review.
    private var ticksSetAside: Set<Int32>?
    /// Not a constant so the offscreen renderer can point it at a fixture; a
    /// warning nobody can render is a warning nobody has checked.
    var syncRoots = SyncRoots.detected()
    @Published var pendingTrash: PendingTrash?
    /// Asked before throwing a scan away. Measuring a whole disk is minutes of
    /// walking, every open tool goes with it, and so does the undo stack — the
    /// part nobody expects, because the items are still in the Trash and this
    /// was the only thing that knew where they came from.
    @Published var pendingNewScan = false
    /// Asked before measuring again. The button looks like a refresh and a
    /// whole disk is minutes of walking, during which nothing can be looked
    /// at; pressing it out of curiosity used to cost exactly that. The folders
    /// are the ones a drop asked to add, so the same question covers both.
    @Published var pendingRescan: [URL]?
    /// True between pressing Stop and the walk noticing. The walk is
    /// cooperative, so there is a moment where the scan is ending rather than
    /// running, and the button has to say so instead of taking a second press.
    @Published private(set) var stopping = false

    /// How far carrying on a stopped scan has come, or nil when that is not
    /// happening. The tree stays on screen and fills in as it goes.
    @Published private(set) var resuming: LiveTree.ResumeProgress?
    private var resumeToken: CancelToken?

    /// True when the tree on screen is what a stopped scan had reached.
    /// Everything it shows is true and none of it is the whole picture.
    var scanIsPartial: Bool { stats?.cancelled == true }
    @Published var hasFullDiskAccess = FileActions.hasFullDiskAccess()

    @AppStorage("appearance") var appearance: Appearance = .system {
        willSet { objectWillChange.send() }
    }


    /// What is in here, and what is in here twice. Re-emitted like the rest, so
    /// the panels that read `model.duplicates` did not have to be re-pointed
    /// for the move.
    let reports = ReportsModule()
    private var reportsRelay: AnyCancellable?

    /// Shared with the space module rather than owned by either: it caches a
    /// hash per folder against the tree's own revision, and two modules asking
    /// the same question of the same tree should not pay for it twice.
    private let signatureCache = SignatureCache()

    var summary: SubtreeSummary? {
        get { reports.summary } set { reports.summary = newValue }
    }
    var duplicates: [DuplicateEntry] {
        get { reports.duplicates } set { reports.duplicates = newValue }
    }
    var folderMatches: [FolderEntry] {
        get { reports.folderMatches } set { reports.folderMatches = newValue }
    }
    var largeFiles: [LargeFile] {
        get { reports.largeFiles } set { reports.largeFiles = newValue }
    }
    var summarizing: Bool {
        get { reports.summarizing } set { reports.summarizing = newValue }
    }
    var reportProgress: MatchProgress? { reports.progress }
    /// The report rows on screen answer the previous question; see
    /// `ReportsModule.stale`.
    var reportStale: Bool { reports.stale }
    var verifications: [Int64: VerifyStatus] {
        get { reports.verifications } set { reports.verifications = newValue }
    }
    var openMatches: Set<Int64> {
        get { reports.openMatches } set { reports.openMatches = newValue }
    }
    var matchGroups: [[Int32]] {
        get { reports.matchGroups } set { reports.matchGroups = newValue }
    }
    var copiesReclaimable: Int64 { reports.reclaimable }

    /// Every match open, or every one closed: the Copies header control.
    var allMatchesOpen: Bool { reports.allMatchesOpen }
    func setAllMatchesOpen(_ open: Bool) { reports.setAllMatchesOpen(open) }

    /// Offscreen rendering has no async phase, so layout must run inline.
    var renderMode = false

    var tree: LiveTree? { session.tree }

    private var activeScanner: DiskScanner?
    private var scanTask: Task<Void, Never>?
    /// Which scan the app is currently listening to.
    ///
    /// Cancelling a scan does not stop it instantly: the token is cooperative,
    /// so the detached task keeps going until the walk notices, then delivers a
    /// partial result and calls back. Without a stamp to check, that callback
    /// belonged to nobody in particular — it cleared the scanner handle of the
    /// scan that had replaced it and pushed the UI back to the start screen
    /// while the new scan was still running, which then finished and dropped a
    /// result onto a screen that had moved on.
    private(set) var scanGeneration = 0

    init() {
        // The session is a separate object, so its changes are separate events.
        // Re-emitting them keeps every existing view — all of which observe
        // this object — seeing the scan exactly as before.
        sessionRelay = session.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        spaceRelay = space.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        searchRelay = search.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        filesRelay = files.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        reportsRelay = reports.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        mapRelay = map.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        // Moving to another folder makes every open report stale. The map does
        // not know a report exists; this is where that is decided. The space
        // suggestions are for the folder being browsed too, and used to stay
        // on the old one until some change on the disk swapped them over.
        map.onNavigated = { [weak self] in
            self?.refreshSummary()
            if self?.openTabs.contains(.space) == true { self?.reloadCleanup() }
        }
        // An open Quick Look panel follows the selection, as the Finder's does.
        quickLookRelay = map.$selection.removeDuplicates().dropFirst().sink { [weak self] node in
            self?.showInQuickLookIfOpen(node)
        }
        // A tick refers to a node in the report that produced it — unless a
        // review is open, in which case it refers to a decision being made.
        //
        // A tick on a copy survives a reload only where the fresh report still
        // lists that node as a copy. Node ids are stable within one tree, so
        // it is the same file and the new report vouches for it. A tick whose
        // set has gone is dropped: its twin may have been deleted, and what
        // was an extra is then the only one left.
        //
        // A tick that no report ever listed as a copy — made in the files
        // table or the largest list — is a plain "this one", and stays for as
        // long as the file does. Dropping those as well meant a selection
        // built in one tool was wiped by a refresh in another.
        reports.onLoaded = { [weak self] before in
            guard let self, self.reviewing == nil, !self.checked.isEmpty else { return }
            let listed = Set(self.reports.matchGroups.joined())
            let wereCopies = Set(before.joined())
            let standing: Set<Int32> = self.tree?.withStore { store in
                // Gone, not only flagged: removing a folder flags the folder
                // alone, and a tick on something inside it is as stale.
                self.checked.filter { $0 > 0 && $0 < Int32(store.count) && !store.isGone($0) }
            } ?? []
            self.checked = self.checked.filter {
                listed.contains($0) || (!wereCopies.contains($0) && standing.contains($0))
            }
        }
        changesRelay = changes.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        compareSettingsRelay = compareSettings.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        compareRelay = compare.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        volumes = VolumeInfo.mountedVolumes()
        if volumes.first(where: { $0.path == selectedVolumePath }) == nil {
            selectedVolumePath = volumes.first?.path ?? "/"
        }
        // Something sensible to scan on opening, in the same list the user
        // edits, rather than a separate default hidden behind a picker.
        // "/" and not the Data volume: the disk list names the startup disk by
        // its mount point, so seeding the other one would leave the default
        // target unticked in that list and showing up as a stray folder. The
        // scan expands "/" to both volumes on its own.
        scanTargets = RootSet.normalize(["/"]).roots
        refreshVolume()
        observeVisibility()
        observeMenus()
        observeMounts()
    }

    private var mountObservers: [NSObjectProtocol] = []

    /// The list of disks is what is mounted *now*. Plugging a drive in used to
    /// leave it out of the chooser until the app was restarted.
    private func observeMounts() {
        let centre = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            mountObservers.append(centre.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in self?.refreshVolumes() }
            })
        }
    }

    /// A disk that was plugged in after launch is still a disk.
    func refreshVolumes() {
        volumes = VolumeInfo.mountedVolumes()
    }

    /// True when this volume is one of the things about to be measured.
    func isTargeted(_ volume: VolumeInfo) -> Bool {
        scanTargets.contains(volume.path)
    }

    func toggle(_ volume: VolumeInfo) {
        if scanTargets.contains(volume.path) {
            removeTarget(volume.path)
        } else {
            addTargets([URL(fileURLWithPath: volume.path)])
        }
    }

    /// The volumes the chosen targets actually live on, in the order the
    /// targets were given. One capacity bar per disk being measured: showing a
    /// single disk's bar while measuring two is a screen that misstates itself.
    /// The breakdown for one volume, built from the roots that live on it.
    ///
    /// Scanning two disks at once produced one `reconciliation` for the whole
    /// scan, and every capacity screen showed it — so the bytes measured on one
    /// disk were compared against the used figure of another. Two unrelated
    /// quantities in one sentence, presented as an accounting.
    ///
    /// Computed when a breakdown is opened rather than kept up to date: it is a
    /// walk, and nobody is looking at it most of the time.
    func reconciliation(for volume: VolumeInfo) -> Reconciliation? {
        guard let tree else { return nil }
        let mine = tree.roots.filter { path in
            volumeMountPoint(path).map(RootSet.physicalDisk) == volume.path
        }
        guard !mine.isEmpty else { return nil }

        let totals = tree.withStore { store -> SubtreeTotals in
            // One root: node zero is that folder. Several: node zero is
            // synthetic and each root is a child of it.
            guard store.isMultiRoot else { return Aggregate.totals(store: store, root: 0) }
            return mine.reduce(SubtreeTotals()) { running, path in
                guard let node = store.find(path: path) else { return running }
                return running + Aggregate.totals(store: store, root: node)
            }
        }
        var out = Reconciliation(
            volumeUsed: volume.used,
            scannedPhysical: totals.physical,
            datalessLogical: totals.datalessLogical,
            hardlinkDuplicateLogical: totals.hardlinkDuplicateLogical,
            unreadableDirectories: totals.unreadableDirectories,
            snapshotCount: Snapshots.list(volume: volume.path).count,
            // Whole-volume only when the roots on *this* volume cover it.
            scanRootIsWholeVolume: RootSet.coversWholeVolume(mine),
            datalessCount: totals.datalessCount,
            hardlinkDuplicateCount: totals.hardlinkDuplicateCount)
        // The clone figures are the scan's, and the tree cannot split them by
        // volume. They belong to this one only when every root is on it.
        if mine.count == tree.roots.count {
            let stats = tree.stats
            out.clonedFiles = stats.clonedFiles
            out.cloneSharedBytes = stats.cloneSharedBytes
        }
        return out
    }

    var targetedVolumes: [VolumeInfo] {
        let paths = tree?.roots ?? scanTargets
        var seen = Set<String>()
        var out: [VolumeInfo] = []
        for path in paths {
            guard let mount = volumeMountPoint(path) else { continue }
            // The startup disk mounts twice and is one disk. Without folding
            // them, ticking it produced two identical bars for "Macintosh HD".
            let disk = RootSet.physicalDisk(mount)
            guard seen.insert(disk).inserted, let info = VolumeInfo.forPath(disk) else { continue }
            out.append(info)
        }
        return out.isEmpty ? [volume].compactMap { $0 } : out
    }

    // MARK: - Doing nothing while nobody is looking

    /// Assumed true until told otherwise: an offscreen render has no window at
    /// all, and starting out "invisible" would defer work that has no later
    /// moment to happen in.
    private var windowIsVisible = true
    private var rebuildWhenVisible = false
    private var lastVolumeRefresh = Date.distantPast
    private var visibilityObserver: NSObjectProtocol?

    /// Occlusion, not activation. A window can be entirely covered by another
    /// app while this one is still frontmost by some measures, and it can be
    /// perfectly readable beside the editor the user is actually typing in.
    /// What decides whether laying out a treemap is worth doing is whether any
    /// pixel of it is on screen, which is the one thing occlusion state means.
    private func observeVisibility() {
        visibilityObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeOcclusionStateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.visibilityChanged() }
        }
    }

    private func visibilityChanged() {
        let visible = NSApp.occlusionState.contains(.visible)
        guard visible != windowIsVisible else { return }
        windowIsVisible = visible
        // The tree keeps following the filesystem either way; only the rate
        // changes. Coming back to a stale window is the failure this app is
        // meant not to have.
        tree?.setSuspended(!visible)
        guard visible, rebuildWhenVisible else { return }
        rebuildWhenVisible = false
        refreshVolume()
        rebuild()
    }

    /// Free space moves in gigabytes over minutes, not between two filesystem
    /// events a few milliseconds apart, and asking for it means asking the
    /// volume about purgeable space. Every few seconds is as often as anyone
    /// can read it.
    private func refreshVolumeIfStale(after seconds: TimeInterval = 5) {
        guard Date().timeIntervalSince(lastVolumeRefresh) >= seconds else { return }
        lastVolumeRefresh = Date()
        refreshVolume()
    }

    /// The capacity bar describes the volume the scan actually lives on, which
    /// for a folder scan is the volume containing it, not the one last picked.
    func refreshVolume() {
        volume = VolumeInfo.forPath(tree?.roots.first ?? scanTargets.first ?? selectedVolumePath)
    }

    var isMultiRoot: Bool { (tree?.roots.count ?? 0) > 1 }

    /// Total of the folder currently on screen, for the sunburst hub.
    var currentDirectoryBytes: Int64 {
        guard let tree else { return 0 }
        let node = currentDirectory
        return tree.withStore { store in
            guard node >= 0, node < Int32(store.count) else { return 0 }
            return usePhysicalSize ? store.totalPhysical[Int(node)] : store.totalLogical[Int(node)]
        }
    }

    // MARK: - Naming a root

    // MARK: - Scan targets

    /// Folders the user has added, ticked or not.
    ///
    /// A disk stays in the list whether or not it is ticked, because the list
    /// of disks is what is mounted. A folder had no such list: `scanTargets`
    /// was both the folders and the choice, so leaving one out of a scan meant
    /// deleting it and typing it in again next time. Now the two are separate
    /// for folders as well, and the × means forget it rather than skip it.
    @Published private(set) var addedFolders: [String] = []

    func addTargets(_ urls: [URL]) {
        for path in urls.map(\.path) where !addedFolders.contains(path) {
            addedFolders.append(path)
        }
        let candidates = scanTargets + urls.map(\.path)
        let normalized = RootSet.normalize(candidates)
        scanTargets = normalized.roots
        rejectedRoots = normalized.rejected
        refreshVolume()
    }

    /// True when this folder will be measured: ticked, or already inside
    /// something else that is.
    func isTargeted(folder path: String) -> Bool {
        scanTargets.contains(path) || coveringTarget(path) != nil
    }

    /// The ticked root that already contains this folder, if any. Adding a
    /// folder inside a ticked disk is absorbed by normalisation, so the row has
    /// to say it is covered rather than appear unticked while being measured.
    func coveringTarget(_ path: String) -> String? {
        scanTargets.first { $0 != path && RootSet.isInside(path, $0) }
    }

    func toggle(folder path: String) {
        // Nothing to toggle while a ticked disk contains it: unticking here
        // would not leave it out, and pretending otherwise is worse than
        // saying so.
        guard coveringTarget(path) == nil else { return }
        if scanTargets.contains(path) {
            removeTarget(path)
        } else {
            addTargets([URL(fileURLWithPath: path)])
        }
    }

    /// Drops it from the list entirely, which is what the × has always meant.
    func forgetFolder(_ path: String) {
        addedFolders.removeAll { $0 == path }
        removeTarget(path)
    }

    func removeTarget(_ path: String) {
        scanTargets.removeAll { $0 == path }
        rejectedRoots = []
        refreshVolume()
    }

    func clearTargets() {
        scanTargets = []
        addedFolders = []
        rejectedRoots = []
        refreshVolume()
    }

    /// Opens the standard folder chooser. Multiple selection is allowed because
    /// measuring several folders as one total is the point.
    func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.shared[.chooseFolders]
        panel.message = L10n.shared[.choosePanelMessage]
        if panel.runModal() == .OK { addTargets(panel.urls) }
    }

    var isScanning: Bool { if case .scanning = phase { return true }; return false }

    // MARK: - Scanning

    var canScan: Bool { !scanTargets.isEmpty }

    func scan() {
        guard canScan else { return }
        cancelScan()                       // bumps the generation
        let generation = scanGeneration
        let targets = scanTargets
        let path = targets[0]
        tree?.stopWatching()
        session.adopt(nil)
        liveActive = false
        // The supplier closes over the tree. Left in place it would hold the
        // old one in memory and go on answering comparisons from it.
        compare.alreadyScanned = nil
        layoutCache.set(TreemapLayout(key: "", cells: [], info: [:]))
        phase = .scanning(ScanProgressSnapshot(nodes: 0, directories: 0, bytes: 0, path: path, fraction: 0))

        let scanner = DiskScanner()
        activeScanner = scanner

        // Both callbacks are built here, on the main actor, so the detached
        // task captures two immutable closures rather than a mutable `self`.
        let report: @Sendable (ScanProgressSnapshot) -> Void = { [weak self] snapshot in
            Task { @MainActor in self?.applyProgress(snapshot, from: generation) }
        }
        let finish: @Sendable (ScanResult) -> Void = { [weak self] result in
            Task { @MainActor in self?.applyResult(result, from: generation) }
        }

        scanTask = Task.detached(priority: .userInitiated) {
            var options = ScanOptions(roots: targets)
            options.threadCount = min(12, ProcessInfo.processInfo.activeProcessorCount)
            let result = scanner.scan(options) { p in
                report(ScanProgressSnapshot(nodes: p.nodes, directories: p.directories,
                                            bytes: p.bytes, path: p.currentPath, fraction: p.fraction))
            }
            finish(result)
        }
    }

    /// Progress from a scan that may no longer be the one on screen.
    func applyProgress(_ snapshot: ScanProgressSnapshot, from generation: Int) {
        guard scanGeneration == generation, isScanning else { return }
        phase = .scanning(snapshot)
    }

    /// The end of a scan, which may have been superseded while it wound down.
    func applyResult(_ result: ScanResult, from generation: Int) {
        guard scanGeneration == generation else { return }
        activeScanner = nil
        stopping = false
        // A stopped scan holds a partial tree. It is shown as exactly that —
        // marked incomplete, with the folders it never reached named as
        // unknown — because half a disk is often the answer somebody stopped
        // for. Stopped before anything was read, there is nothing to show.
        if result.stats.cancelled, result.store.count < 2 {
            phase = .idle
        } else {
            adopt(LiveTree(result: result))
        }
    }

    func cancelScan() {
        activeScanner?.cancelToken.cancel()
        scanTask?.cancel()
        activeScanner = nil
        scanTask = nil
        // Anything still in flight now speaks for a scan nobody is listening to.
        scanGeneration &+= 1
        stopping = false
        // A scan being carried on belongs to the tree that is about to go.
        resumeToken?.cancel()
        resumeToken = nil
        resuming = nil
    }

    // MARK: - Carrying on a scan that was stopped

    /// Walks only the folders the stopped scan never reached. Nothing on
    /// screen is thrown away, so there is nothing to ask about first.
    func resumeScan() {
        guard let tree, scanIsPartial, resuming == nil else { return }
        let token = CancelToken()
        resumeToken = token
        resuming = LiveTree.ResumeProgress(done: 0, total: stats?.unscannedDirectories ?? 0,
                                           path: "")
        let threads = min(12, ProcessInfo.processInfo.activeProcessorCount)
        let report: @Sendable (LiveTree.ResumeProgress) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, self.resumeToken === token else { return }
                self.resuming = step
            }
        }
        let finish: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.resumeEnded(tree, token) }
        }
        Task.detached(priority: .userInitiated) {
            tree.resumeScan(cancel: token, threadCount: threads, progress: report)
            finish()
        }
    }

    /// Stops carrying on. What was added so far stays, and the rest stays
    /// marked as not scanned.
    func stopResuming() { resumeToken?.cancel() }

    /// The walk has ended — finished, or stopped again. Either way the tree
    /// knows more than it did, and may now be whole.
    func resumeEnded(_ live: LiveTree, _ token: CancelToken) {
        guard tree === live, resumeToken === token else { return }
        resumeToken = nil
        resuming = nil
        stats = live.stats
        refreshVolume()
        describeScan(of: live)
        hasFullDiskAccess = FileActions.hasFullDiskAccess()
        rebuild()
        // Copies and changes were held back while the tree was partial; this
        // is where they are first worked out, if it no longer is.
        if openTabs.contains(.changes), !scanIsPartial {
            report { try changes.loadHistory(tree: live) }
        }
        refreshLiveViews()
    }

    /// What depends on how much of the disk the tree covers: the accounting
    /// against the volume, the stored record of the scan, and whether a
    /// comparison may be answered from it.
    private func describeScan(of live: LiveTree) {
        let found = live.stats
        if let v = volume {
            reconciliation = Reconciliation(
                volumeUsed: v.used,
                scannedPhysical: found.totalPhysical,
                datalessLogical: found.datalessLogical,
                hardlinkDuplicateLogical: found.hardlinkDuplicateLogical,
                unreadableDirectories: found.unreadableDirectories,
                snapshotCount: Snapshots.list(volume: "/").count,
                scanRootIsWholeVolume: RootSet.coversWholeVolume(live.roots))
        }
        // Half a disk is not a record of the disk: stored, it would make the
        // next full scan look as though everything had doubled.
        if !found.cancelled { recordDigest(of: live) }
        // A comparison of two folders that are already in this scan can be
        // answered from it. Wired here rather than asked for later, because the
        // comparison runs off the main thread and must close over the tree
        // rather than over anything on a screen.
        //
        // Not from a scan that was stopped early: a folder it did not finish
        // would be compared as though the missing half were not there.
        if found.cancelled {
            compare.alreadyScanned = nil
        } else {
            compare.alreadyScanned = { path in
                guard case .success(let reused) = live.withStore({
                    ScanReuse.offer($0, folder: path, watching: live.liveUpdatesActive)
                }) else { return nil }
                return reused
            }
        }
    }

    /// Stop the running scan and keep what it has found so far.
    ///
    /// Only the token is cancelled. The generation is left alone so the
    /// partial result that follows still belongs to this scan and is shown;
    /// `cancelScan` is the one that abandons a scan outright.
    func stopScanning() {
        guard isScanning, let scanner = activeScanner else {
            cancelScan()
            phase = .idle
            return
        }
        stopping = true
        scanner.cancelToken.cancel()
    }

    /// Measure the same things again — after asking, when there is a scan on
    /// screen to lose. `adding` is for a folder dropped onto a finished scan.
    func requestRescan(adding urls: [URL] = []) {
        if tree == nil { rescan(adding: urls) } else { pendingRescan = urls }
    }

    func rescan(adding urls: [URL] = []) {
        pendingRescan = nil
        if !urls.isEmpty { addTargets(urls) }
        scan()
    }

    /// Measure something else, without relaunching the app.
    ///
    /// Everything derived from the old tree goes with it. Node indices mean
    /// nothing across two scans, so a selection, a tick list or a set of
    /// findings carried over would point at whatever now happens to sit at
    /// that index — and the tick list is the one that feeds the Trash.
    /// Nothing to lose before a scan exists, so nothing to ask about.
    func requestNewScan() {
        if tree == nil { newScan() } else { pendingNewScan = true }
    }

    func newScan() {
        cancelScan()
        tree?.stopWatching()
        session.adopt(nil)
        liveActive = false
        compare.alreadyScanned = nil
        stats = nil
        reconciliation = nil
        rejectedRoots = []
        rootsSpanVolumes = false
        map.clear()
        checked = []
        ticksSetAside = nil
        reviewing = nil
        space.clear()
        files.clear()
        reports.clear()
        reviewGroups = []
        // Was `currentDigest = nil`, which left the comparison, the entry it
        // was against and the history list standing. `openChanges` only
        // auto-compares when there is no comparison yet, so after a rescan the
        // screen kept showing a diff computed from the digest of a scan that no
        // longer existed — and kept skipping the one it should have made.
        changes.clear()
        // Trashed items are still in the Trash and still recoverable from
        // Finder; the app just can no longer be the one to put them back,
        // because "back" was a place in a tree that no longer exists.
        undoStack = []
        liveRefreshTask?.cancel()
        phase = .idle
        refreshVolume()
    }

    func adopt(_ live: LiveTree) {
        session.adopt(live)
        stats = live.stats
        refreshVolume()
        session.buildRootNames(live.roots)
        rejectedRoots = live.rejectedRoots
        // The startup disk is two volumes but one physical disk, so the
        // "more than one disk" note would be noise there.
        rootsSpanVolumes = !RootSet.coversWholeVolume(live.roots)
            && Set(live.roots.compactMap(volumeMountPoint)).count > 1
        live.onChange = { [weak self] in
            Task { @MainActor in self?.treeChanged() }
        }
        live.onCompactionDue = { [weak self, weak live] in
            Task { @MainActor in
                guard let live else { return }
                self?.compactionDue(live)
            }
        }
        live.startWatching()
        liveActive = live.liveUpdatesActive
        // After watching has begun: whether a comparison may be answered from
        // the tree depends on it.
        describeScan(of: live)
        hasFullDiskAccess = FileActions.hasFullDiskAccess()
        map.openAtTheRoot(of: live)
        // Everything that names a node from the tree being replaced, dropped
        // here rather than whenever the next report happens to finish. The tick
        // list was cleared by that callback, which left a window between a scan
        // ending and its report loading where a tick pointed at whatever now
        // sat at that index — and the tick list is what feeds the bulk Trash.
        // The ticks set aside for a suggestion's review name the same nodes.
        checked = []
        ticksSetAside = nil
        space.clear()
        reports.clear()
        files.dropRows()
        phase = .ready
        rebuild()
        if openTabs.contains(.files) { files.reload(in: tree) }
        // The layout is restored from the last run, so a report pane can be in
        // front before anything has been clicked. Without this the app opens on
        // an empty "Largest" or "Types" and only fills it once the user touches
        // something — which reads as the scan having found nothing.
        refreshSummary()
    }

    // MARK: - Compacting the tree
    //
    // docs/adr-2026-12-01-live-tree-compaction.md. The tree says when a
    // compaction is due; this decides when it is safe, and rewrites every
    // node id the app holds in the same turn as the swap.

    /// Moves with every compaction, so a view holding a node id of its own —
    /// the pointer's cell — can let it go.
    @Published private(set) var treeEpoch = 0

    /// What keeps a compaction from being applied right now.
    enum CompactionBlocker: Equatable {
        case review, trashConfirmation, sync, verification, scan, resume, menu
    }

    /// Nil when a compaction may be applied. Each of these is either the user
    /// looking at node ids they are about to act on, or work that holds node
    /// ids across moments it does not control.
    var compactionBlocker: CompactionBlocker? {
        if reviewing != nil { return .review }
        if pendingTrash != nil { return .trashConfirmation }
        if compare.syncRunning { return .sync }
        if reports.verifying { return .verification }
        if isScanning { return .scan }
        if resuming != nil { return .resume }
        // A context menu's actions captured their node when it was built,
        // and the chosen one fires as tracking ends.
        if menusOpen > 0 || Date().timeIntervalSince(lastMenuClosed) < 1 { return .menu }
        return nil
    }

    private var compactionUnderWay = false
    private var menusOpen = 0
    private var lastMenuClosed = Date.distantPast
    private var menuObservers: [NSObjectProtocol] = []

    private func observeMenus() {
        let center = NotificationCenter.default
        menuObservers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                               queue: .main) { [weak self] _ in
                Task { @MainActor in self?.menusOpen += 1 }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil,
                               queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.menusOpen = max(0, self.menusOpen - 1)
                    self.lastMenuClosed = Date()
                }
            },
        ]
    }

    /// The tree has more dead rows than its threshold allows. Asked after
    /// every flush while that is so; a moment that is not safe is skipped
    /// and the next flush asks again.
    func compactionDue(_ live: LiveTree) {
        guard tree === live, !compactionUnderWay, compactionBlocker == nil else { return }
        compactionUnderWay = true
        live.prepareCompaction { [weak self] prepared in
            Task { @MainActor in self?.compactionPrepared(prepared, for: live, waited: 0) }
        }
    }

    /// How long a prepared copy may wait for a safe moment and a free lock.
    /// Flushes wait with it, so this bounds how stale the tree can get.
    static let compactionPatience: TimeInterval = 20

    private func compactionPrepared(_ prepared: LiveTree.PreparedCompaction?, for live: LiveTree,
                                    waited: TimeInterval) {
        guard let prepared else { compactionUnderWay = false; return }
        guard tree === live else {
            live.discard(prepared)
            compactionUnderWay = false
            return
        }
        if compactionBlocker == nil {
            switch live.tryCommit(prepared) {
            case .committed(let done):
                compactionUnderWay = false
                applyCompaction(done)
                return
            case .stale:
                compactionUnderWay = false
                return
            case .busy:
                break
            }
        }
        guard waited < Self.compactionPatience else {
            live.discard(prepared)
            compactionUnderWay = false
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.compactionPrepared(prepared, for: live, waited: waited + 0.5)
        }
    }

    /// Compacts now, on whatever is open, and applies it. For the tests,
    /// which need a compaction at a chosen moment — including the moments the
    /// gates exist for, to show what happens if one is ever let through.
    @discardableResult
    func compactNow() -> Bool {
        guard let tree, let done = tree.compactNow() else { return false }
        applyCompaction(done)
        return true
    }

    /// Every node id the app holds, rewritten through the remap, in the turn
    /// the tree was swapped in, so nothing reads an old id against the new
    /// store. Anything in flight that answers in old ids is cancelled and
    /// asked again.
    ///
    /// The gates keep the review sheet, the trash confirmation and running
    /// checks out of this. Should one be open anyway, the sheet and the
    /// confirmation close (their ids are renumbered first, so the ticks come
    /// back right) and the check stops; the trash path also refuses ids from
    /// another epoch on its own.
    func applyCompaction(_ compaction: LiveTree.Compaction) {
        let began = DispatchTime.now().uptimeNanoseconds
        let ticksBefore = checked.count
        checked = compaction.map(checked)
        ticksSetAside = ticksSetAside.map(compaction.map)
        reviewGroups = reviewGroups.map(compaction.map).filter { $0.count > 1 }
        if reviewing != nil { cancelBulkTrash() }
        pendingTrash = nil
        map.remap(compaction)
        // Each returns whether it dropped a walk in flight; asked again below.
        let dropped = [reports.remap(compaction), space.remap(compaction),
                       files.remap(compaction), search.remap(compaction)]
        treeEpoch = compaction.epoch
        rebuild()
        if dropped.contains(true) { scheduleLiveRefresh() }
        Telemetry.record("app.compact", [
            "before": .int(Int64(compaction.rowsBefore)), "after": .int(Int64(compaction.rowsAfter)),
            "ticks": .int(Int64(checked.count)), "ticksDropped": .int(Int64(ticksBefore - checked.count)),
            "walksDropped": .int(Int64(dropped.filter { $0 }.count)),
            "remapMs": .double(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6),
        ])
    }

    private func treeChanged() {
        // Rebuilding rows and re-laying out a treemap nobody can see is pure
        // battery. The work is not skipped, it is deferred to the moment the
        // window is on screen again.
        guard windowIsVisible else { rebuildWhenVisible = true; return }
        refreshVolumeIfStale()
        rebuild()
        scheduleLiveRefresh()
    }

    private var liveRefreshTask: Task<Void, Never>?

    /// The tools that read the tree, brought up to date after it moved.
    ///
    /// The map rebuilds on every flush because that is cheap and it is what the
    /// user is looking at. These are whole-tree walks — the copy pass is a
    /// signature per folder — so they wait for the tree to stop moving first.
    /// FSEvents arrives in bursts, and a build running in a watched folder
    /// would otherwise start a walk, throw it away, and start another.
    private func scheduleLiveRefresh() {
        liveRefreshTask?.cancel()
        // Then they rest in proportion to what the last one cost. Waiting for
        // quiet is not enough on a whole disk, where something is always being
        // written: a copy pass that takes a minute was being started again
        // every couple of seconds for as long as its tab was open.
        let rest = min(120, reports.lastDuration * 10)
            - Date().timeIntervalSince(reports.lastFinished)
        let delay = max(1.2, rest)
        liveRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.refreshLiveViews()
        }
    }

    /// Everything open that reads the tree. Each part decides for itself
    /// whether it is wanted: nothing here recomputes for a screen nobody has
    /// opened.
    func refreshLiveViews() {
        guard let tree else { return }
        refreshSummary()
        if openTabs.contains(.files) { files.reload(in: tree) }
        if openTabs.contains(.space) { reloadCleanup(quiet: true) }
        // A result list that stopped following the tree is worse than an empty
        // one: it looks like an answer. Both of these were left standing when
        // the disk moved underneath them.
        if openTabs.contains(.search), !findText.isEmpty { runFind() }
        if openTabs.contains(.changes), !scanIsPartial { changes.refresh(tree) }
    }

    /// Whole-subtree reports. The walk lives in the reports module; what stays
    /// here is the question only the app can answer — whether anything is
    /// showing one, and whether copies are part of it.
    func refreshSummary() {
        guard let tree, wantsAReport else { return }
        reports.load(tree: tree, root: currentDirectory, physical: usePhysicalSize,
                     includeDuplicates: wantsDuplicateReport, cache: signatureCache)
    }

    /// Who is asking for a report, and whether copies are part of it.
    ///
    /// This used to read the map's side panel and nothing else, which was true
    /// while the copy report only existed as one of that panel's four views.
    /// It is a tool of its own now, so the panel is one of two things that can
    /// want the answer.
    /// A pane in a background tab is not being looked at, so it does not get a
    /// walk of the whole subtree computed for it. `visiblePanes` is one per
    /// group — the one in front — which is exactly what the two segmented
    /// pickers used to mean.
    private var wantsAReport: Bool {
        map.visiblePanes.contains { $0 != .contents && $0.panel != nil }
            || openTabs.contains(.duplicates)
    }

    ///
    /// Never from a scan that was stopped early. A folder the walk did not
    /// reach has no contents as far as the tree knows, so two of them — or two
    /// folders each missing a different half — would be reported as copies,
    /// on the screen whose whole purpose is choosing what to delete.
    private var wantsDuplicateReport: Bool {
        !scanIsPartial
            && (map.visiblePanes.contains(.copies) || openTabs.contains(.duplicates))
    }

    /// Blocking report used by the offscreen renderer, which has no async pass.
    func refreshSummarySync() {
        guard let tree else { return }
        reports.loadSynchronously(tree: tree, root: currentDirectory,
                                  physical: usePhysicalSize,
                                  includeDuplicates: wantsDuplicateReport,
                                  cache: signatureCache)
    }

    // MARK: - Choosing things to remove

    func toggleChecked(_ node: Int32) {
        if checked.contains(node) { checked.remove(node) }
        else if !wouldBeTheLastCopy(node), !isNeverTouch(node) { checked.insert(node) }
        if reviewing != nil { refreshReviewPlan() }
    }

    /// Whether a row is ticked for the Trash, and the reason when it cannot be.
    /// One answer for every list that carries a tick, so a row refused in one
    /// of them is refused, in the same words, in all of them.
    func tickState(_ node: Int32) -> (ticked: Bool, refusal: String?) {
        if checked.contains(node) { return (true, nil) }
        if isNeverTouch(node) { return (false, neverTouchReason(node)) }
        if wouldBeTheLastCopy(node) { return (false, L10n.shared[.keepsOneCopy]) }
        return (false, nil)
    }

    /// True when the planner would drop this node for the never-touch list:
    /// it is on the list, inside something that is, or a folder holding
    /// something that is.
    ///
    /// Adding a path to the list already unticks what is under it, but the list
    /// outlives the session: the copy report does not filter by it, so *Select
    /// extras* would tick a folder excluded months ago. The card then said
    /// "Trash" beside it while the planner dropped it — two screens describing
    /// the same item differently, on the screen that decides what is deleted.
    /// The planner's own predicate, so the two cannot drift apart again: this
    /// used to ask only "inside", and a folder holding a never-touch path
    /// ticked, counted, and was dropped at the plan.
    func isNeverTouch(_ node: Int32) -> Bool {
        guard let tree, !excludedPaths.isEmpty else { return false }
        let path = tree.withStore { $0.path(node) }
        return NeverTouch.touches(path, excludedPaths)
    }

    /// Which of the two reasons stops a tick `isNeverTouch` refused: the item
    /// is on the list, or it is a folder holding something that is.
    func neverTouchReason(_ node: Int32) -> String {
        let path = tree?.withStore { $0.path(node) } ?? ""
        let held = NeverTouch.touches(path, excludedPaths)
            && !excludedPaths.contains { RootSet.isInside(Firmlinks.displayPath(path), $0) }
        return L10n.shared[held ? .refuseHoldsExcluded : .refuseExcluded]
    }

    /// Keeps exactly this copy and removes the others in its group. One click
    /// for the decision the screen is actually asking about.
    func keepOnly(_ node: Int32, in group: ReviewGroup) {
        for member in group.members {
            if member.node == node || isNeverTouch(member.node) { checked.remove(member.node) }
            else { checked.insert(member.node) }
        }
        if reviewing != nil { refreshReviewPlan() }
    }

    /// True when ticking this would leave a group with nothing in it. The
    /// planner refuses that too; stopping the tick is better, because it says
    /// so before the user has built a selection they cannot use.
    func wouldBeTheLastCopy(_ node: Int32) -> Bool {
        Self.wouldBeTheLastCopy(node, ticked: checked, groups: copyGroupsInForce)
    }

    /// The sets of copies a tick is judged against right now.
    ///
    /// While a review is open those are the review's own groups. This used to
    /// read the copy report's whatever was on screen, and a review opened from
    /// a cleanup suggestion brings its groups with it — so with the report not
    /// loaded, a row that would empty its set still took the tick, and the
    /// refusal only came later from the planner.
    private var copyGroupsInForce: [[Int32]] { reviewing != nil ? reviewGroups : matchGroups }

    private static func wouldBeTheLastCopy(_ node: Int32, ticked: Set<Int32>,
                                           groups: [[Int32]]) -> Bool {
        for group in groups where group.contains(node) {
            if !group.contains(where: { $0 != node && !ticked.contains($0) }) { return true }
        }
        return false
    }

    // MARK: - Deciding many at once

    /// Ticks or unticks a whole list in one go.
    ///
    /// The same two rules a single tick obeys, applied one item at a time so
    /// they hold for the list as a whole: nothing on the never-touch list, and
    /// never the last copy of a set. Ticking runs back to front, so the copy
    /// left standing in each set is the first one listed.
    func setChecked(_ nodes: [Int32], going: Bool) {
        var next = checked
        if going {
            let groups = copyGroupsInForce
            for node in nodes.reversed() where !next.contains(node) {
                guard !Self.wouldBeTheLastCopy(node, ticked: next, groups: groups),
                      !isNeverTouch(node) else { continue }
                next.insert(node)
            }
        } else {
            next.subtract(nodes)
        }
        guard next != checked else { return }
        checked = next
        if reviewing != nil { refreshReviewPlan() }
    }

    /// In every set of copies that has a member the test accepts, keeps those
    /// and ticks the rest. A set with no such member is left as it is: the
    /// rule says nothing about it, and guessing would be deciding for the user.
    func keepInEachGroup(_ groups: [ReviewGroup], where keep: (ReviewMember) -> Bool) {
        var next = checked
        for group in groups where group.isCopyGroup {
            let kept = group.members.filter(keep)
            guard !kept.isEmpty else { continue }
            for member in group.members {
                if keep(member) || isNeverTouch(member.node) { next.remove(member.node) }
                else { next.insert(member.node) }
            }
        }
        guard next != checked else { return }
        checked = next
        if reviewing != nil { refreshReviewPlan() }
    }

    /// Keeps one copy of each set by its date — the newest or the oldest —
    /// and ticks the others. Two copies with the same date tie toward the
    /// first listed.
    func keepByDate(_ groups: [ReviewGroup], newest: Bool) {
        var keepers = Set<Int32>()
        for group in groups where group.isCopyGroup {
            let best = group.members.enumerated().min { a, b in
                let (x, y) = (a.element.modified, b.element.modified)
                if x != y { return newest ? x > y : x < y }
                return a.offset < b.offset
            }
            if let best { keepers.insert(best.element.node) }
        }
        keepInEachGroup(groups) { keepers.contains($0.node) }
    }

    /// Every extra copy in the report ticked, and the review opened on the
    /// lot. Ticking moves nothing; the review is where the choosing happens,
    /// and it has the room and the tools for it that a side panel has not.
    func reviewAllCopies() {
        setChecked(matchGroups.flatMap { $0 }, going: true)
        requestBulkTrash()
    }

    /// Ticks every copy but the first. The first is a choice the user can undo
    /// by hand — nothing here decides which copy is the real one.
    func checkExtras(_ copies: [PathRef]) {
        for copy in copies.dropFirst()
        where !wouldBeTheLastCopy(copy.id) && !isNeverTouch(copy.id) {
            checked.insert(copy.id)
        }
    }

    func clearChecked() { checked = [] }

    var checkedBytes: Int64 {
        guard let tree else { return 0 }
        return tree.withStore { store in
            checked.reduce(0) { total, tick in
                let node = store.current(tick)
                guard node > 0, node < Int32(store.count), !store.isGone(node) else { return total }
                return total + store.totalPhysical[Int(node)]
            }
        }
    }

    // MARK: - What changed since last time

    private func recordDigest(of live: LiveTree) {
        changes.record(live)
    }

    /// Opens a tool the way that tool needs to be opened.
    ///
    /// Several of them have to be told to go and fetch something once they are
    /// on screen — the cleanup search, the change history, the table's first
    /// page. `open` is the tab bookkeeping alone, so anything that shows a
    /// tool by name goes through here instead, and no screen opens empty
    /// because its caller forgot the second line.
    func openTool(_ tab: ModuleTab) {
        switch tab {
        case .space: openCleanup()
        case .changes: openChanges()
        case .search: openFind()
        case .compare: openCompare()
        case .files: openFiles()
        case .home, .map, .duplicates: open(tab)
        }
    }

    func openFiles() {
        let wasClosed = !openTabs.contains(.files)
        open(.files)
        if wasClosed, let tree { files.reload(in: tree) }
    }

    func openChanges() {
        open(.changes)
        // The tool says why instead, when the scan was stopped early.
        guard !scanIsPartial else { return }
        report { try changes.loadHistory(tree: tree) }
    }

    func compare(with entry: SnapshotStore.Entry) {
        report { try changes.compare(with: entry, tree: tree) }
    }

    /// A module says a stored digest is unreadable by throwing; saying so on
    /// screen is this object's job, because the toast is shared and a module
    /// that writes to it directly is a module that cannot be opened twice.
    private func report(_ work: () throws -> Void) {
        do {
            try work()
        } catch {
            Telemetry.problem("snapshot.read", Telemetry.cause(error))
            toast = L10n.shared[.snapshotUnreadable]
        }
    }

    /// Opens the folder a change points at, which is the only useful next step
    /// from a list of things that grew.
    func revealChange(_ change: FolderChange) {
        guard let node = tree?.withStore({ $0.find(path: change.path) }) else {
            FileActions.revealInFinder([URL(fileURLWithPath: change.path)])
            return
        }
        open(.map)
        enter(node)
    }

    // MARK: - Where the easy space is

    func openCleanup() {
        open(.space)
        reloadCleanup()
    }

    func reloadCleanup(quiet: Bool = false) {
        guard let tree else { return }
        space.load(tree: tree, root: currentDirectory,
                   cache: signatureCache, excluding: excludedPaths,
                   quiet: quiet, withCopies: !scanIsPartial)
    }

    /// A suggestion never deletes. It fills the selection and hands over to the
    /// same confirmation list a hand-made selection ends up in.
    func review(_ suggestion: CleanupSuggestion) {
        // A stale suggestion was worked out for another folder: dimmed on
        // screen, and refused here too, whoever asks.
        guard !suggestion.nodes.isEmpty, !space.stale else { return }
        // Stays on the tool it was asked from. This used to bring the map
        // forward first, so cancelling the review left the user on a different
        // screen from the one they had been reading.
        //
        // What was ticked by hand is set aside, not replaced. This used to
        // overwrite it, so thirty ticks made in the copies list were gone the
        // moment a suggestion was opened for a look. They come back when the
        // review closes, whichever way it closes.
        if ticksSetAside == nil { ticksSetAside = checked }
        checked = Set(suggestion.nodes)
        Telemetry.record("cleanup.review", ["kind": .text(suggestion.kind.rawValue),
                                            "items": .int(Int64(suggestion.itemCount)),
                                            "bytes": .int(suggestion.bytes)])
        // A copy suggestion is judged against the groups it came from, so the
        // review can show which copy it proposes keeping.
        requestBulkTrash(groups: suggestion.groups)
    }

    // MARK: - Finding one thing

    /// The filter box narrows the folder being browsed, which answers "what is
    /// in here". This answers "where is that", over the whole tree.
    func openFind() {
        open(.search)
        if !findText.isEmpty { runFind() }
    }

    func runFind() {
        guard let tree else { return }
        search.run(in: tree)
    }

    func showMoreFind() {
        guard let tree else { return }
        search.showMore(in: tree)
    }

    /// Show a found item where it lives: open its folder, put the selection on
    /// it, and leave the sheet. Finding something and being told only its path
    /// would make the user do the navigating twice.
    func focus(_ item: FoundItem) { focus(node: item.node) }

    func focus(node: Int32) {
        open(.map)
        map.reveal(node)
    }


    // MARK: - Handing the result to another program

    /// Writes the scan as JSON another program can read.
    ///
    /// The same document the `diskmap` command prints, so a script and a person
    /// get the same shape. Cleanup suggestions ride along when they have
    /// already been worked out; copies do not, because finding them is a second
    /// pass and a save dialog is the wrong place to spend a minute. The command
    /// line takes --duplicates for that.
    func exportResults() {
        guard let tree, let stats else {
            toast = L10n.shared[.nothingToExport]
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = defaultExportName()
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let volumes = targetedVolumes
        let suggestions = self.suggestions
        let document = tree.withStore { store -> Data? in
            var doc = Export.document(store: store, stats: stats, volumes: volumes)
            if !suggestions.isEmpty {
                Export.addSuggestions(to: &doc, store: store, suggestions: suggestions)
            }
            return try? Export.encode(doc)
        }
        guard let document else {
            toast = L10n.shared[.exportFailed]
            return
        }
        do {
            try document.write(to: url, options: .atomic)
            toast = L10n.shared.exportedTo(url.lastPathComponent, shortBytes(Int64(document.count)))
        } catch {
            toast = L10n.shared[.exportFailed]
        }
    }

    private func defaultExportName() -> String {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let label = rootLabel.replacingOccurrences(of: "/", with: "-")
        return "diskmap-\(label)-\(stamp.string(from: Date())).json"
    }

    func showTrashInFinder() {
        FileActions.revealInFinder([URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")])
    }

    // MARK: - Bulk trash

    func requestBulkTrash(groups: [[Int32]]? = nil) {
        guard tree != nil, !checked.isEmpty else {
            toast = L10n.shared[.nothingToRemove]
            return
        }
        reviewGroups = groups ?? matchGroups
        rebuildReview()
        if reviewing?.isEmpty == true {
            // The review can come back empty for more than one reason, and
            // cancelling drops the refusal that says which — so every one of
            // them used to report the never-touch list. Ticking a scan root
            // was answered with "everything picked is on the never-touch
            // list", which is not what happened and not what to do about it.
            let why = reviewRefusalText
            cancelBulkTrash()
            toast = why ?? L10n.shared[.allExcluded]
        }
    }

    private func rebuildReview() {
        guard let tree else { return }
        reviewing = tree.withStore {
            TrashPlanner.review(store: $0, selected: checked, groups: reviewGroups,
                                syncRoots: syncRoots, excluded: excludedPaths)
        }
        refreshReviewPlan()
    }

    /// Recomputed on every tick, so the total at the bottom is always the total
    /// of what is ticked right now.
    func refreshReviewPlan() {
        guard let tree else { return }
        reviewEpoch = tree.epoch
        switch tree.withStore({
            TrashPlanner.plan(store: $0, selected: checked, groups: reviewGroups,
                              syncRoots: syncRoots, excluded: excludedPaths)
        }) {
        case .success(let plan): reviewPlan = plan; reviewRefusal = nil
        case .failure(let refusal): reviewPlan = nil; reviewRefusal = refusal
        }
    }

    func cancelBulkTrash() {
        reviewing = nil
        reviewPlan = nil
        reviewRefusal = nil
        if let before = ticksSetAside {
            checked = before
            ticksSetAside = nil
        }
    }

    var reviewRefusalText: String? { reviewRefusal.map(localizedRefusal) }

    /// Re-plans from the tree as it is now and acts only if that matches what
    /// was on screen. Between showing the list and pressing the button the disk
    /// can move, and a stale plan is a plan to delete the wrong thing.
    func confirmBulkTrash() {
        guard let tree, let approved = reviewPlan else { return }
        // The plan on screen names nodes of the epoch it was made in.
        guard tree.epoch == reviewEpoch else {
            Telemetry.problem("bulk.stale", "the tree was compacted under the review")
            toast = L10n.shared[.selectionChanged]
            return
        }

        let fresh = tree.withStore {
            TrashPlanner.plan(store: $0, selected: checked, groups: reviewGroups,
                              syncRoots: syncRoots, excluded: excludedPaths)
        }
        guard case .success(let plan) = fresh else {
            if case .failure(let refusal) = fresh { toast = localizedRefusal(refusal) }
            return
        }
        guard Set(plan.items.map(\.node)) == Set(approved.items.map(\.node)) else {
            Telemetry.problem("bulk.stale", "the tree changed between preview and confirmation")
            toast = L10n.shared[.selectionChanged]
            reviewing = tree.withStore {
                TrashPlanner.review(store: $0, selected: checked, groups: reviewGroups,
                                    syncRoots: syncRoots, excluded: excludedPaths)
            }
            reviewPlan = plan
            return
        }
        let epoch = reviewEpoch
        cancelBulkTrash()
        // The approved descriptions, not the fresh ones: a file rewritten in
        // place keeps its node, and the fresh plan describes it as it is now.
        performTrash(approved.items.map { ($0.node, $0.bytes, $0.length, $0.modified, $0.path) },
                     epoch: epoch,
                     label: L10n.shared.freedBytes(shortBytes(approved.bytes)))
    }

    private func localizedRefusal(_ refusal: TrashRefusal) -> String {
        switch refusal {
        case .nothingSelected: L10n.shared[.nothingToRemove]
        case .wouldRemoveEveryCopy(let name): L10n.shared.wouldRemoveEveryCopy(name)
        case .includesAScanRoot: L10n.shared[.cannotRemoveScanRoot]
        case .outsideTheScannedTree: L10n.shared[.cannotRemoveOutside]
        case .macOSDependsOnIt(let path): L10n.shared.macOSDependsOn((path as NSString).lastPathComponent)
        case .noTrashOnVolume(let volume): L10n.shared.noTrashOnVolume(volume)
        }
    }

    // MARK: - Deep verification

    func verifyMatch(id: Int64, nodes: [Int32]) {
        guard let tree else { return }
        reports.verifyMatch(id: id, nodes: nodes, tree: tree)
    }

    func cancelVerify(id: Int64) { reports.cancelVerify(id: id) }
    func cancelAllVerifications() { reports.cancelAllVerifications() }

    /// Blocking scan used by the offscreen renderer.
    func scanSynchronously() {
        var options = ScanOptions(roots: scanTargets)
        options.threadCount = min(12, ProcessInfo.processInfo.activeProcessorCount)
        adopt(LiveTree(result: DiskScanner().scan(options)))
    }

    // MARK: - Comparing two folders

    func openCompare(left: String? = nil, right: String? = nil) {
        open(.compare)
        compare.openCompare(left: left, right: right)
    }

    /// Opens the sheet with one side already filled in, from a folder in the
    /// tree or from one of the copies the app found.
    ///
    /// The one thing the comparison cannot do for itself: it reads two folders
    /// and holds no tree, so starting from a node in the scanned one is this
    /// object's job.
    func compareWith(_ node: Int32) {
        // A sync in progress keeps the tool and its sides; see
        // `CompareModule.runComparison`.
        guard !syncRunning else { open(.compare); return }
        guard let tree, let path = tree.withStore({ store -> String? in
            guard node >= 0, node < Int32(store.count) else { return nil }
            return store.path(node)
        }) else { return }
        compareLeft = path
        compareRight = ""
        compare.clearResult()
        comparePage = .diff
        open(.compare)
        compare.chooseCompareSide(.right)
    }

    // Straight pass-throughs. The screens still observe this object, so they
    // keep calling it; re-pointing them at the module is a separate step and
    // deliberately not bundled with the move.
    var canCompare: Bool { compare.canCompare }
    var compareIncludedCount: Int { compare.compareIncludedCount }
    func runComparison() { compare.runComparison() }
    func cancelComparison() { compare.cancelComparison() }
    func chooseCompareSide(_ side: Side) { compare.chooseCompareSide(side) }

    /// Sets one side from a path that is already known — a drop, or a folder
    /// picked somewhere else in the app.
    ///
    /// A file resolves to the folder holding it. Dropping a file on a folder
    /// comparison is a near miss rather than a mistake, and refusing it teaches
    /// nothing.
    /// Takes one folder as the next side of a comparison, whichever side that
    /// turns out to be.
    ///
    /// The Finder can only hand over what is selected, and two folders in
    /// different places cannot be selected together. So they arrive one at a
    /// time and this decides what each one means: the first fills the left
    /// side and waits, the second fills the right and runs. A third starts
    /// over — two folders are already being compared, so the next pick is the
    /// beginning of the next question rather than a third answer to this one.
    ///
    /// The same folder twice is not a mistake worth refusing; it is a slip,
    /// and it leaves the side it was already on alone.
    @discardableResult
    func offerToCompare(_ url: URL) -> Side? {
        guard let path = folderPath(of: url) else { return nil }
        if compareLeft.isEmpty {
            setCompareSide(.left, url)
            return .left
        }
        if path == compareLeft { return .left }
        if compareRight.isEmpty || path == compareRight {
            setCompareSide(.right, url)
            return .right
        }
        compare.compareRight = ""
        setCompareSide(.left, url)
        return .left
    }

    /// The folder a chosen item means. A file is taken as the folder holding
    /// it, the same way a file dropped onto a comparison well is.
    private func folderPath(of url: URL) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path,
                                             isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? url.path : url.deletingLastPathComponent().path
    }

    func setCompareSide(_ side: Side, _ url: URL) {
        guard !syncRunning, let path = folderPath(of: url) else { return }
        if side == .left { compareLeft = path } else { compareRight = path }
        compare.clearResult()
        if canCompare { runComparison() }
    }
    func swapCompareSides() { compare.swapCompareSides() }

    /// Something dropped onto a screen that shows a scan: measure it too.
    ///
    /// Three screens took this drop and each wrote out the two lines itself.
    /// The chooser is deliberately not one of them — dropping onto a list of
    /// things to scan means "add it to the list", and starting the scan there
    /// would take the choice away.
    @discardableResult
    func measureAlso(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        // Measuring one more folder means measuring all of it again, which
        // throws the scan on screen away. A drop is easy to make by accident.
        requestRescan(adding: urls)
        return true
    }

    /// One side chosen and the other still empty, which is what picking two
    /// folders one right-click at a time looks like halfway through.
    var oneSideIsWaiting: Bool { compareLeft.isEmpty != compareRight.isEmpty }
    func rebuildCompareRows() { compare.rebuildCompareRows() }
    func openTheDifferences(_ tree: DiffTree) { compare.openTheDifferences(tree) }
    func compareCount(_ filter: CompareFilter) -> Int? { compare.compareCount(filter) }
    func compareInclusion(_ tree: DiffTree, _ id: Int32) -> RowInclusion {
        compare.compareInclusion(tree, id)
    }
    func toggleCompareInclusion(_ tree: DiffTree, _ id: Int32) {
        compare.toggleCompareInclusion(tree, id)
    }
    func includeEveryDecision() { compare.includeEveryDecision() }
    func includeNoDecision() { compare.includeNoDecision() }
    func toggleCompareExpanded(_ id: Int32) { compare.toggleCompareExpanded(id) }
    func isCompareExpanded(_ id: Int32) -> Bool { compare.isCompareExpanded(id) }
    func isRedundant(_ side: Side) -> Bool { compare.isRedundant(side) }
    func verifyComparison() { compare.verifyComparison() }
    func cancelCompareVerify() { compare.cancelCompareVerify() }
    func backToComparison() { compare.backToComparison() }
    func runSync() { compare.runSync() }
    func cancelSync() { compare.cancelSync() }
    func revealTrashedBySync() { compare.revealTrashedBySync() }

    func closeCompare() {
        close(.compare)
    }

    /// Both planners need the sync roots and the never-touch list, which are
    /// shared with everything else that removes files, so they are handed over
    /// rather than read from inside the comparison.
    func previewSync() {
        compare.previewSync(syncRoots: syncRoots, excluded: excludedPaths)
    }

    func previewRemoveRedundant(_ side: Side) {
        compare.previewRemoveRedundant(side, syncRoots: syncRoots, excluded: excludedPaths)
    }

    // MARK: - Actions

    func reveal(_ node: Int32) {
        guard let url = url(of: node) else { return }
        FileActions.revealInFinder([url])
    }

    /// The file Quick Look is showing, or nil. The window's
    /// `quickLookPreview` shows it and clears it when the panel closes.
    @Published var quickLookURL: URL?

    /// Shows the item in Quick Look, or closes the panel if it is open —
    /// the space bar does both, as it does in the Finder. A file whose bytes
    /// are only in iCloud is not shown: previewing it would download it, and
    /// a tool for finding space should not fill it as a side effect.
    func quickLook(_ node: Int32) {
        if quickLookURL != nil { quickLookURL = nil; return }
        quickLookURL = previewable(node)
    }

    private var quickLookRelay: AnyCancellable?

    /// A new selection while the panel is open is shown in it; one that
    /// cannot be shown closes it rather than leaving the last file up.
    private func showInQuickLookIfOpen(_ node: Int32?) {
        guard quickLookURL != nil else { return }
        quickLookURL = node.flatMap(previewable)
    }

    /// The URL to show, or nil — with the reason said — for a file whose
    /// bytes are only in iCloud.
    private func previewable(_ node: Int32) -> URL? {
        guard let tree, let url = url(of: node) else { return nil }
        if tree.withStore({ $0.flagSet(node).contains(.dataless) }) {
            toast = L10n.shared[.quickLookInICloud]
            return nil
        }
        return url
    }

    /// What a node is, as something the rest of the system can act on.
    ///
    /// Built from the stored name bytes rather than from `path`, which is text
    /// and cannot carry a name the volume allowed and Unicode does not.
    func url(of node: Int32) -> URL? {
        guard let tree else { return nil }
        return tree.withStore { store in
            guard node >= 0, node < Int32(store.count) else { return nil }
            return store.url(node)
        }
    }

    func copyPath(_ node: Int32) {
        guard let tree else { return }
        FileActions.copyToPasteboard(tree.withStore { $0.path(node) })
        toast = L10n.shared[.pathCopied]
    }

    /// Folders and large files ask first. Everything smaller goes straight to
    /// the Trash, which is recoverable and undoable anyway.
    func requestTrash(_ node: Int32) {
        // Asked before the sheet, not after: being told a folder is a scan root
        // is only useful while it is still a question. The plan is made again
        // at the moment of the click, because the sheet can sit open for a
        // while and the disk does not wait.
        guard let candidate = planOne(node) else { return }
        // Everything is confirmed, whatever its size or kind. This used to send
        // a file under five gigabytes straight to the Trash on one click of a
        // context menu — the only route in the app that acted without saying
        // what it was about to do, and the one that is easiest to hit by
        // accident, since the item under the pointer when the menu opened is
        // not always the item the eye was on.
        pendingTrash = PendingTrash(node: candidate.node, name: candidate.name,
                                    bytes: candidate.bytes,
                                    itemCount: candidate.itemCount,
                                    isDirectory: candidate.isDirectory,
                                    length: candidate.length, modified: candidate.modified,
                                    path: candidate.path, epoch: tree?.epoch ?? 0)
    }

    /// One node through the same planner every other route to the Trash uses,
    /// or nil with the reason on screen.
    ///
    /// This path used to check only that the id was in range and not marked
    /// removed, and go. A scan root is node zero *only in a single-root scan* —
    /// scan several folders and each root is a node above zero, so one
    /// right-click would have taken a whole scanned folder. The never-touch
    /// list was not consulted here at all.
    ///
    /// No groups: the never-empty-a-group rule protects a bulk selection from
    /// wiping a set of copies, and somebody pointing at one file is not making
    /// that mistake.
    private func planOne(_ node: Int32) -> TrashCandidate? {
        guard let tree else { return nil }
        let outcome = tree.withStore {
            TrashPlanner.plan(store: $0, selected: [node],
                              syncRoots: syncRoots, excluded: excludedPaths)
        }
        switch outcome {
        case .failure(let refusal):
            toast = localizedRefusal(refusal)
            return nil
        case .success(let plan):
            if let item = plan.items.first { return item }
            // Dropped rather than refused. The planner tells the two apart, and
            // silence here would look exactly like a Trash that worked.
            if plan.excluded > 0 {
                toast = L10n.shared[.refuseExcluded]
            } else {
                // Gone between the menu opening and the click, so its path may
                // belong to something else entirely by now.
                Telemetry.problem("trash", "target no longer exists")
                toast = L10n.shared[.itemGone]
                rebuild()
            }
            return nil
        }
    }

    func confirmPendingTrash() {
        guard let p = pendingTrash else { return }
        pendingTrash = nil
        // The sheet named a node of one epoch of the tree. A compaction since
        // has renumbered it, and planning `p.node` now would plan whatever
        // row holds that number.
        guard tree?.epoch == p.epoch else {
            Telemetry.problem("trash", "the tree was compacted under the confirmation")
            toast = L10n.shared[.selectionChanged]
            return
        }
        // Planned again for the rules; described as the sheet showed it.
        guard let item = planOne(p.node) else { return }
        performTrash([(item.node, item.bytes, p.length, p.modified, p.path)], epoch: p.epoch,
                     label: L10n.shared.freedBytes(shortBytes(item.bytes)))
    }

    /// The one place anything is moved to the Trash. Everything above it
    /// decides *what*; this decides nothing.
    private func performTrash(_ targets: [(node: Int32, bytes: Int64, length: Int64, modified: Int32,
                                           path: String)],
                              epoch: Int, label: String) {
        guard let tree, !targets.isEmpty else { return }
        // Every node id here was read from the tree in `epoch`. A compaction
        // since then renumbered the tree, and the same numbers now name other
        // rows: nothing is moved on their word.
        guard tree.epoch == epoch else {
            Telemetry.problem("trash", "node ids from before a compaction")
            toast = L10n.shared[.selectionChanged]
            return
        }
        // Each target carries the length and date the person approved, so the
        // one place anything is moved to the Trash can check that it is still
        // that thing. Not the tree's current figures: a relist updates a
        // rewritten file in place under the same node, and the tree would then
        // vouch for whatever is there now.
        //
        // The URL is built here, from the store, rather than carried in from
        // whoever planned this. A node keeps its path — a rename or a
        // replacement marks the old one removed and appends a new one — and a
        // path that made the journey through a `String` cannot arrive with
        // U+FFFD in it and name something else.
        let described: [FileActions.Target] = tree.withStore { store in
            // A node the tree does not have is a node nothing can vouch for,
            // so it is dropped rather than trashed on no description at all.
            targets.compactMap { t -> FileActions.Target? in
                guard t.node > 0, t.node < Int32(store.count) else { return nil }
                // And each one still where it was approved. A node keeps its
                // path for as long as it exists, so a node whose path differs
                // is not the node that was approved, whatever renumbered it.
                guard store.path(t.node) == t.path else { return nil }
                let folder = store.isDirectory(t.node)
                return FileActions.Target(
                    url: store.url(t.node), node: t.node, bytes: t.bytes, isFolder: folder,
                    length: folder ? -1 : t.length, modified: t.modified)
            }
        }
        // Nothing left that is still what was approved. Saying "freed" here
        // would describe a Trash that did nothing.
        guard !described.isEmpty else {
            Telemetry.problem("trash", "no target is still the node that was approved")
            toast = L10n.shared[.itemGone]
            rebuild()
            return
        }
        do {
            let (trashed, failures) = try FileActions.moveToTrash(described)
            for item in trashed {
                // Reflect it now; the FSEvents relist that follows is a no-op.
                tree.markRemoved(item.node)
                checked.remove(item.node)
                if selection == item.node { select(nil) }
            }
            if !trashed.isEmpty {
                // A tick inside a folder that just went went with it. Asked
                // of the node a tick now stands for, since a relist may have
                // renumbered it.
                let gone = tree.withStore { store in
                    checked.filter { node in
                        let now = store.current(node)
                        return now > 0 && now < Int32(store.count) && store.isGone(now)
                    }
                }
                checked.subtract(gone)
                reports.forget(Set(trashed.map(\.node)))
                undoStack.append(TrashBatch(items: trashed))
                Telemetry.record("action.trash", [
                    "items": .int(Int64(trashed.count)),
                    "physical": .int(trashed.reduce(0) { $0 + $1.bytesFreed }),
                ])
            }
            if let first = failures.first {
                Telemetry.problem("trash", first.cause,
                                  ["failed": .int(Int64(failures.count))])
                toast = failures.count == 1
                    ? (first.errorDescription ?? "")
                    : L10n.shared.someCouldNotBeTrashed(failures.count, trashed.count)
            } else {
                toast = label
            }
            refreshVolume()
            rebuild()
            // Was `if panel != .contents`, which is a narrower question than
            // the one that matters: the copy report is a tab of its own now, so
            // trashing something while it was open and the side panel happened
            // to be showing contents left the trashed row sitting in it,
            // tickable. `refreshLiveViews` asks each tool whether it is open.
            refreshLiveViews()
        } catch {
            Telemetry.problem("trash", Telemetry.cause(error))
            toast = error.localizedDescription
        }
    }

    /// Undoes the whole batch, because that is what was done.
    func undoLastTrash() {
        guard let batch = undoStack.popLast() else { return }
        var restored = 0
        var lastFailure: String?
        var lastCause = ""
        var stillInTheTrash: [TrashedItem] = []
        for item in batch.items {
            do { try FileActions.restore(item); restored += 1 }
            catch {
                lastFailure = error.localizedDescription
                lastCause = (error as? FileActionError)?.cause ?? Telemetry.cause(error)
                stillInTheTrash.append(item)
            }
        }
        // Whatever did not come back is still in the Trash and still belongs
        // somewhere, and this app was the only thing that knew where. Dropping
        // the batch on a failure spent the undo without doing it — put the
        // remainder back so a second press can try again once whatever was in
        // the way is out of it.
        if !stillInTheTrash.isEmpty { undoStack.append(TrashBatch(items: stillInTheTrash)) }

        // Only the folders that actually got something back need re-reading.
        var parents = Set<String>()
        for item in batch.items { parents.insert(item.originalURL.deletingLastPathComponent().path) }
        for parent in parents { tree?.refresh(directory: parent) }

        if let lastFailure, restored < batch.items.count {
            Telemetry.problem("undo", lastCause,
                              ["restored": .int(Int64(restored)),
                               "of": .int(Int64(batch.items.count))])
            toast = restored == 0
                ? L10n.shared.couldNotRestore(lastFailure)
                : L10n.shared.restoredSome(restored, batch.items.count)
        } else {
            Telemetry.record("action.undo", ["items": .int(Int64(restored))])
            toast = batch.items.count == 1
                ? L10n.shared.restored(batch.items[0].originalURL.lastPathComponent)
                : L10n.shared.restoredCount(restored)
        }
        refreshVolume()
        rebuild()
        refreshLiveViews()
    }

}
