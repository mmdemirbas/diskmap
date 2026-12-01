import DiskMapCore
import SwiftUI

/// The disk map itself: the scan, the picture of it, and everything that reads
/// only from it.
///
/// Split out of the window when the tools became panes. Almost all of this was
/// `ContentView` a moment ago and none of it changed — but the capacity bars,
/// the breadcrumb, the size pickers and the item count are the map's, not the
/// window's, and leaving them on the window meant they stood above every tool
/// as a header that appeared to belong to all of them.
struct MapTool: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var loc = L10n.shared
    @Environment(\.colorScheme) private var scheme

    /// Which volume's breakdown is open, rather than whether *a* breakdown is.
    /// With two disks measured together, "the reconciliation" was one screen
    /// built from both and shown for either.
    @State private var explaining: VolumeInfo?
    @State private var showUnreadable = false

    var body: some View {
        mapTab
            .sheet(item: $explaining) { volume in
                ReconciliationSheet(volume: volume,
                                    reconciliation: model.reconciliation(for: volume),
                                    renderMode: model.renderMode)
                    .preferredColorScheme(model.appearance.colorScheme)
            }
    }

    private func failure(_ msg: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                .foregroundStyle(Palette.warning(scheme))
            Text(msg).foregroundStyle(.secondary)
            Button(loc[.tryAgain]) { model.scan() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var mapTab: some View {
        switch model.phase {
        case .idle:            StartView(model: model)
        case .scanning(let p): ScanningView(progress: p, stopping: model.stopping) {
            model.stopScanning()
        }
        case .failed(let msg): failure(msg)
        case .ready:           results
        }
    }

    private var results: some View {
        VStack(spacing: 0) {
            // One bar per disk being measured, and only here. How full a disk
            // is answers a question the map asks; it says nothing about a
            // folder comparison or a search, and standing above every tool it
            // read as a header belonging to all of them.
            ForEach(model.targetedVolumes) { v in
                CapacityBar(volume: v) { explaining = v }
                Divider()
            }
            if model.scanIsPartial {
                partialBanner
                Divider()
            }
            toolbar
            Divider()
            // Was a fixed split: one picture on the left, one table on the
            // right, each chosen from a segmented picker. Those seven views are
            // not alternatives to each other, so the area is now divided the
            // way the user divided it.
            //
            // The details panel stays outside the dock. It describes whatever
            // is selected, wherever that selection was made, so it belongs to
            // the window rather than to one pane — and it is the panel the
            // no-drift work pinned to a fixed height.
            HStack(spacing: 0) {
                MapDock(model: model)
                Divider()
                // An inspector: fixed width, pinned to the top, its own
                // background. The space below it is empty because there is
                // nothing else to say about one selection — the same shape
                // every inspector on this platform has.
                DetailsPanel(model: model)
                    .frame(width: 320, alignment: .top)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(Color(nsColor: .controlBackgroundColor))
            }
            Divider()
            statusBar
        }
        .acceptsFolders(renderMode: model.renderMode) { model.measureAlso($0) }
    }

    /// Above everything the scan produced, for as long as it is on screen: a
    /// stopped scan is true as far as it goes, and every number below it has
    /// to be read knowing how far that was.
    private var partialBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Palette.purgeable(scheme))
            if let step = model.resuming {
                // The rest is being walked. The tree stays on screen and fills
                // in, so this says how far along it is and how to stop.
                ProgressView(value: Double(step.done), total: Double(max(step.total, 1)))
                    .frame(width: 120)
                Text("\(loc[.resumingScan])  \(step.done) / \(step.total)")
                    .font(.system(size: 12)).lineLimit(1)
                Text(step.path).font(.system(size: 10)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Button(loc[.cancelScan]) { model.stopResuming() }.controlSize(.small)
                    .tip(loc[.cancelScan], loc[.tipStop], effect: .safe(loc[.tipOnlyView]))
            } else {
                Text(loc.partialBanner(model.stats?.unscannedDirectories ?? 0))
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(loc[.partialFinish]) { model.resumeScan() }.controlSize(.small)
                    .tip(loc[.partialFinish], loc[.tipPartialFinish],
                         effect: .safe(loc[.tipResumeEffect]))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Palette.purgeable(scheme).opacity(0.12))
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack).tip(loc[.goBack])
                Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.canGoForward).tip(loc[.goForward])
                Button { model.goUp() } label: { Image(systemName: "chevron.up") }
                    .disabled(model.currentDirectory == 0)
                    .tip(loc[.enclosingFolder])
            }

            viewportScroller(renderMode: model.renderMode, axis: .horizontal) {
                HStack(spacing: 3) {
                    ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { idx, crumb in
                        if idx > 0 {
                            Image(systemName: "chevron.right").font(.system(size: 8))
                                .foregroundStyle(.tertiary)
                        }
                        Button(crumbLabel(crumb)) { model.enter(crumb.id) }
                            .buttonStyle(.plain)
                            .font(.system(size: 12,
                                          weight: idx == model.breadcrumb.count - 1 ? .semibold : .regular))
                            .foregroundStyle(idx == model.breadcrumb.count - 1
                                             ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .padding(.horizontal, 5).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 4)
                                .fill(idx == model.breadcrumb.count - 1
                                      ? Color.secondary.opacity(0.14) : Color.clear))
                            .contentShape(Rectangle())
                    }
                }
            }

            Spacer(minLength: 8)

            TextField(loc[.filter], text: $model.filterText)
                .textFieldStyle(.roundedBorder).frame(width: 120)
                .onChange(of: model.filterText) { _, _ in model.rebuild() }
                .tip(loc[.filter], loc[.tipFilter], effect: .safe(loc[.tipOnlyView]))

            // Shortcuts to three other tools, each wearing the icon and the
            // colour it has on its card and its tab.
            Button { model.openFind() } label: { toolIcon(.search) }
                .tip(loc[ModuleTab.search.key], loc[ModuleTab.search.blurb],
                     effect: .safe(loc[.tipOpensBeside]))
                .keyboardShortcut("f", modifiers: .command)

            Button { model.openCompare() } label: { toolIcon(.compare) }
                .tip(loc[ModuleTab.compare.key], loc[ModuleTab.compare.blurb],
                     effect: .safe(loc[.tipOpensBeside]))

            Button { model.openCleanup() } label: {
                HStack(spacing: 4) { toolIcon(.space); Text(loc[.freeUpSpace]) }
            }
            .tip(loc[ModuleTab.space.key], loc[ModuleTab.space.blurb],
                 effect: .safe(loc[.tipOpensBeside]))

            Picker("", selection: $model.colourMode) {
                ForEach(ColourMode.allCases) { c in Text(loc[c.shortKey]).tag(c) }
            }
            .pickerStyle(.segmented).frame(width: 104).labelsHidden()
            .tip(loc[.colourBy], loc[.tipColourBy],
                 rows: [Tip.Row(symbol: "square.grid.2x2.fill", loc[.colourTypeShort], loc[.tipColourType]),
                        Tip.Row(symbol: "clock", loc[.colourAgeShort], loc[.tipColourAge])],
                 effect: .safe(loc[.tipOnlyView]))

            Picker("", selection: $model.usePhysicalSize) {
                Text(loc[.onDisk]).tag(true)
                Text(loc[.apparent]).tag(false)
            }
            .pickerStyle(.segmented).frame(width: 148).labelsHidden()
            .onChange(of: model.usePhysicalSize) { _, _ in
                // The report panels count in the same basis as the map, so
                // they are a different answer now too.
                model.rebuild()
                model.refreshSummary()
            }
            // The pair nobody can guess. Each term gets its own line and the
            // line says when it is the one to read.
            .tip(loc[.tipSizeMetric], "",
                 rows: [Tip.Row(color: Palette.used(scheme), loc[.onDisk], loc[.tipOnDisk]),
                        Tip.Row(color: Palette.purgeable(scheme), loc[.apparent], loc[.tipApparent])],
                 effect: .safe(loc[.tipOnlyView]))

            HStack(spacing: 2) {
                // Was a magnifier with a plus on it, which is the zoom-in
                // glyph everywhere else. This button throws the scan away and
                // goes back to the list of things to measure.
                Button { model.requestNewScan() } label: { Image(systemName: "checklist") }
                    .tip(loc[.newScanHelp], loc[.tipNewScan],
                         effect: .caution(loc[.tipNewScanEffect]))
                Button { model.requestRescan() } label: { Image(systemName: "arrow.clockwise") }
                    .tip(loc[.rescan], loc[.tipRescan],
                         effect: .caution(loc[.tipRescanEffect]))
            }

            settingsMenu
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private func toolIcon(_ tool: ModuleTab) -> some View {
        Image(systemName: tool.icon).foregroundStyle(tool.tint ?? .primary)
    }

    /// The synthetic root of a multi-folder scan has no path to show.
    private func crumbLabel(_ crumb: (id: Int32, name: String)) -> String {
        guard crumb.name.isEmpty else { return crumb.name }
        return model.rootLabel
    }

    private var settingsMenu: some View {
        Menu {
            Picker(loc[.appearance], selection: $model.appearance) {
                ForEach(Appearance.allCases) { a in Text(loc[a.key]).tag(a) }
            }
            Picker(loc[.language], selection: $loc.preference) {
                ForEach(L10n.Language.allCases) { l in
                    Text(l == .system ? loc[.appearanceSystem] : l.nativeName).tag(l)
                }
            }
            Section(loc.levelsShown(model.map.levels)) {
                Button(loc[.showMoreLevels]) { model.map.showMoreLevels() }
                    .disabled(!model.map.canShowMoreLevels)
                Button(loc[.showFewerLevels]) { model.map.showFewerLevels() }
                    .disabled(!model.map.canShowFewerLevels)
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 34)
        .tip(loc[.tipSettings])
    }

    /// Why some folders are missing, which ones, and whether anything can be
    /// done about it — the last being the part that depends on the access.
    private func unreadableDetails(_ stats: ScanStats) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.hasFullDiskAccess ? loc[.protectedExplain] : loc[.fdaExplain])
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            if !stats.unreadableSamples.isEmpty {
                Text(loc[.unreadableExamples])
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                // Every sample the scan kept, not the first eight: these are
                // the folders whose sizes are missing from every total.
                // Selectable, so a path can be copied into Finder's Go to
                // Folder or a Terminal.
                GrowingScroller(cap: 220, renderMode: model.renderMode) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(stats.unreadableSamples, id: \.self) { path in
                            Text(path).font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                                .tip(path)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !model.hasFullDiskAccess {
                Button(loc[.openPrivacy]) { FileActions.openFullDiskAccessSettings() }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 520, alignment: .leading)
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            if let s = model.stats {
                Text(loc.itemCount(s.files + s.directories))
                Text(loc.scannedIn(s.elapsed))
                if s.cancelled {
                    Text(loc[.partialStatus]).foregroundStyle(Palette.warning(scheme))
                }
                if model.rootsSpanVolumes {
                    Label(loc[.multipleVolumesNote], systemImage: "externaldrive")
                        .foregroundStyle(.secondary)
                }
                if s.unreadableDirectories > 0 {
                    // Two different things end up in this count. Without Full
                    // Disk Access it is the user's own data being withheld,
                    // and granting access fixes it. With access it is what
                    // macOS opens to no ordinary app at all — and telling
                    // someone to grant what they have already granted reads
                    // as the app being broken.
                    Button { showUnreadable.toggle() } label: {
                        Label(model.hasFullDiskAccess
                              ? loc.unreadableProtected(s.unreadableDirectories)
                              : loc.unreadableWarning(s.unreadableDirectories),
                              systemImage: "lock.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.hasFullDiskAccess
                                     ? AnyShapeStyle(.secondary)
                                     : AnyShapeStyle(Palette.warning(scheme)))
                    .tip(loc[.tipUnreadable])
                    .popover(isPresented: $showUnreadable, arrowEdge: .top) {
                        unreadableDetails(s)
                    }
                }
            }
            Spacer()
            if let toast = model.toast {
                Text(toast).foregroundStyle(.secondary)
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 3_500_000_000)
                        if model.toast == toast { model.toast = nil }
                    }
            }
            // Reserved, not conditional. Appearing after a trash would shove
            // the watching indicator to its left, and the one moment the user
            // is looking at that indicator is right after something moved.
            Button(loc[.undoTrash]) { model.undoLastTrash() }
                .buttonStyle(.link).font(.system(size: 11))
                .disabled(model.undoStack.isEmpty)
                .opacity(model.undoStack.isEmpty ? 0 : 1)
                .accessibilityHidden(model.undoStack.isEmpty)
                .tip(model.undoStack.isEmpty ? "" : loc[.tipUndo])
            HStack(spacing: 5) {
                Circle().fill(model.liveActive ? .green : .gray).frame(width: 7, height: 7)
                Text(model.liveActive ? loc[.watching] : loc[.notWatching])
            }
            .tip(model.liveActive ? loc[.watching] : loc[.notWatching], "",
                 rows: [Tip.Row(color: .green, loc[.watching], loc[.tipWatchOn]),
                        Tip.Row(color: .gray, loc[.notWatching], loc[.tipWatchOff])])
        }
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }
}
