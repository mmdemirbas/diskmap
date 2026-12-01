import DiskMapCore
import SwiftUI

/// What still belongs over the window rather than beside it.
///
/// The tools stopped being sheets because opening one closed another, and are
/// now panes in a dock. Two things stayed sheets on purpose: the never-touch
/// list is a settings dialog, and the confirmation before the Trash is a
/// decision point — letting the tree move while that one is being read is the
/// drift the safety review spent eight passes closing.
private struct Sheets: ViewModifier {
    @ObservedObject var model: AppModel

    /// As large as the window allows. The review was a fixed 720 by 580 —
    /// room for a dozen rows — and it is the screen where two hundred and
    /// fifty decisions are read before anything goes to the Trash. Measured
    /// from the main window, which the sheet itself never is.
    private static var reviewSize: CGSize {
        let window = NSApp?.mainWindow?.contentView?.bounds.size ?? CGSize(width: 1200, height: 800)
        return CGSize(width: max(940, window.width - 60), height: max(600, window.height - 50))
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { model.showExclusions },
                                        set: { model.showExclusions = $0 })) {
                ExclusionsView(model: model)
            }
            .sheet(isPresented: Binding(get: { model.showCompareIgnore },
                                        set: { model.showCompareIgnore = $0 })) {
                CompareIgnoreView(model: model)
            }
            .sheet(isPresented: Binding(get: { model.reviewing != nil },
                                        set: { if !$0 { model.cancelBulkTrash() } })) {
                TrashConfirmView(model: model, groups: model.reviewing ?? [])
                    .frame(width: Self.reviewSize.width, height: Self.reviewSize.height)
            }
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var loc = L10n.shared
    @ObservedObject private var feedback = FeedbackCenter.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            // Above everything, but only a strip: the app works as usual while
            // it waits, and it never comes back for the same crash.
            if feedback.pendingCrash != nil {
                CrashBanner(send: {
                    feedback.pendingCrash = nil
                    feedback.prepare(model: model)
                    openWindow(id: ReportView.windowID)
                }, dismiss: { feedback.pendingCrash = nil })
                Divider()
            }
            ToolDockView(model: model)
            if !model.checked.isEmpty {
                Divider()
                TrashBasketBar(model: model)
            }
        }
        // The map's toolbar carries the breadcrumb plus five controls; below
        // this the breadcrumb is squeezed to nothing before anything else
        // gives way.
        .frame(minWidth: 1080, minHeight: 640)
        // Explicit, rather than inheriting whatever the window happens to be:
        // without it the panels stay light while dark-mode text turns white.
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(model.appearance.colorScheme)
        .modifier(Sheets(model: model))
        .confirmationDialog(loc[.startOverTitle],
                            isPresented: Binding(get: { model.pendingNewScan },
                                                 set: { model.pendingNewScan = $0 }),
                            titleVisibility: .visible) {
            Button(loc[.startOverConfirm], role: .destructive) {
                model.pendingNewScan = false
                model.newScan()
            }
            Button(loc[.cancel], role: .cancel) { model.pendingNewScan = false }
        } message: {
            Text(loc[.startOverBody])
        }
        .confirmationDialog(loc[.rescanTitle],
                            isPresented: Binding(get: { model.pendingRescan != nil },
                                                 set: { if !$0 { model.pendingRescan = nil } }),
                            titleVisibility: .visible) {
            Button(loc[.rescanConfirm], role: .destructive) {
                model.rescan(adding: model.pendingRescan ?? [])
            }
            Button(loc[.cancel], role: .cancel) { model.pendingRescan = nil }
        } message: {
            Text(loc.rescanBody(lastScanSeconds: model.stats?.elapsed,
                                adding: model.pendingRescan?.count ?? 0))
        }
        .confirmationDialog(
            model.pendingTrash.map { loc.confirmTrashTitle($0.name) } ?? "",
            isPresented: Binding(get: { model.pendingTrash != nil },
                                 set: { if !$0 { model.pendingTrash = nil } }),
            presenting: model.pendingTrash
        ) { pending in
            Button(loc[.moveToTrash], role: .destructive) { model.confirmPendingTrash() }
            Button(loc[.cancel], role: .cancel) { model.pendingTrash = nil }
        } message: { pending in
            // A folder from a stopped scan may hold more than was counted, and
            // this sentence is the count the decision is made on.
            Text((pending.isDirectory
                  ? loc.confirmTrashBody(pending.itemCount, shortBytes(pending.bytes))
                  : loc.confirmTrashFileBody(shortBytes(pending.bytes)))
                 + (pending.isDirectory && model.scanIsPartial
                    ? "\n\n" + loc[.partialTrashNote] : ""))
        }
    }
}

struct ScanningView: View {
    let progress: ScanProgressSnapshot
    /// Stop was pressed and the walk has not noticed yet.
    var stopping = false
    var onCancel: () -> Void
    @ObservedObject private var loc = L10n.shared

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            if let f = progress.fraction {
                ProgressView(value: f).frame(width: 360)
                Text(percentString(f)).font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().frame(width: 360)
            }
            Text("\(loc.itemCount(progress.nodes)) · \(loc.folderCount(progress.directories)) · \(shortBytes(progress.bytes))")
                .font(.system(size: 12, design: .monospaced))
            Text(progress.path).font(.caption).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle).frame(width: 460)
            Button(stopping ? loc[.stoppingScan] : loc[.cancelScan], action: onCancel)
                .controlSize(.small).padding(.top, 4)
                .disabled(stopping)
                .tip(loc[.cancelScan], loc[.tipStop], effect: .safe(loc[.tipOnlyView]))
            // Said before the button is pressed: stopping is not losing.
            Text(loc[.stopScanHint]).font(.caption).foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
