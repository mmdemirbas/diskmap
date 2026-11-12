import DiskMapCore
import SwiftUI

/// Picks what to measure: a whole volume, or any number of folders combined
/// into one total. Folders can be dropped straight onto the panel.
struct StartView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var loc = L10n.shared
    @Environment(\.colorScheme) private var scheme
    @State private var isTargeted = false

    /// Wide enough for a disk's name, its bar and its figures on one line.
    private static let panelWidth: CGFloat = 680

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "internaldrive").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(loc[.chooseTarget]).font(.title3.weight(.medium))

            dropPanel.frame(width: Self.panelWidth)

            skipped.frame(width: Self.panelWidth).opacity(model.rejectedRoots.isEmpty ? 0 : 1)

            actions

            if !model.hasFullDiskAccess { accessWarning.padding(.top, 4) }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The figures are read when the screen appears, not when the app was
        // launched: how full a disk is goes stale while the app sits open.
        .onAppear { model.refreshVolumes() }
    }

    // MARK: - One list of things to measure

    /// A disk and a folder are the same kind of thing here: a path to walk.
    ///
    /// They used to be two mechanisms — a picker that chose exactly one volume,
    /// shown only while no folder had been added, and a separate list of
    /// folders. Between them there was no way to measure two disks at once,
    /// which is the obvious thing to want from a tool that adds up space. Now
    /// there is one list. Tick the disks, add the folders, scan the lot.
    private var dropPanel: some View {
        VStack(spacing: 0) {
            sectionHeader(loc[.disksHeader], trailing: { capacityKey })
            ForEach(model.volumes, id: \.path) { volume in
                Divider()
                diskRow(volume)
            }
            Divider()
            sectionHeader(loc[.foldersHeader], trailing: {
                // Present and disabled once added, so the header keeps one shape.
                Button(loc[.addHome]) { model.addTargets([homeFolder]) }
                    .controlSize(.mini)
                    .disabled(model.addedFolders.contains(homeFolder.path))
                    .tip(loc[.tipAddFolder])
                Button(loc[.addMore]) { model.chooseFolders() }.controlSize(.mini)
                    .tip(loc[.tipAddFolder])
            })
            Divider()
            // As tall as the folders added, from the old fixed 108 points up to
            // a cap, and scrolled only past that. Ticking a disk marks a folder
            // inside it as covered without removing its row, so it does not
            // resize the panel under the pointer; only adding or forgetting a
            // folder does, and the rows above the one forgotten stay put.
            GrowingScroller(minHeight: 108, cap: 252, renderMode: model.renderMode) {
                VStack(spacing: 0) {
                    if folderTargets.isEmpty {
                        emptyFolders
                    } else {
                        ForEach(folderTargets, id: \.self) { path in
                            folderRow(path)
                            Divider()
                        }
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isTargeted ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isTargeted ? Color.accentColor : Color(nsColor: .separatorColor),
                              style: StrokeStyle(lineWidth: isTargeted ? 2 : 1)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .acceptsFolders(renderMode: model.renderMode, isTargeted: { isTargeted = $0 }) { urls in
            model.addTargets(urls)
            return true
        }
    }

    private var homeFolder: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// Every folder that has been added, ticked or not, minus anything that is
    /// really one of the mounted disks.
    private var folderTargets: [String] {
        let disks = Set(model.volumes.map(\.path))
        return model.addedFolders.filter { !disks.contains($0) }
    }

    private func sectionHeader<T: View>(_ title: String,
                                        @ViewBuilder trailing: () -> T = { EmptyView() }) -> some View {
        HStack {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private func diskRow(_ volume: VolumeInfo) -> some View {
        let on = model.isTargeted(volume)
        return HStack(spacing: 9) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
            Image(systemName: volume.isRemovable ? "externaldrive" : "internaldrive")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(volume.name).font(.system(size: 12, weight: on ? .medium : .regular))
                    .lineLimit(1)
                Text(volume.path).font(.system(size: 9)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            // How full each disk is, without scanning anything: the volume
            // already knows, and asking it costs nothing. Fixed columns, so
            // the bars of two disks can be compared by running an eye down
            // them.
            fullness(volume)
                .frame(width: 190, height: 9)
            Text(percentString(volume.usedFraction))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(volume.usedFraction >= 0.9
                                 ? AnyShapeStyle(Palette.warning(scheme))
                                 : AnyShapeStyle(.primary))
                .frame(width: 44, alignment: .trailing)
            Text(loc.freeOfTotal(shortBytes(volume.trueAvailable), shortBytes(volume.total)))
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 176, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(volume) }
        .accessibilityElement(children: .combine)
        .tip(volume.name, loc[.tipDiskRow], rows: capacityRows, effect: .safe(loc[.tipOnlyView]))
    }

    /// The same three bands as the capacity bar above a finished scan, in the
    /// same colours: in use, purgeable, free. Purgeable is drawn apart because
    /// the Finder counts it as free and it is not.
    private func fullness(_ volume: VolumeInfo) -> some View {
        let purgeable = max(0, min(volume.purgeable, volume.used))
        let parts: [(Color, Int64)] = [
            (Palette.used(scheme), volume.used - purgeable),
            (Palette.purgeable(scheme), purgeable),
            (Palette.free(scheme), max(0, volume.trueAvailable)),
        ]
        return GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Rectangle().fill(part.0)
                        .frame(width: volume.total > 0
                               ? max(0, geo.size.width * CGFloat(part.1) / CGFloat(volume.total) - 1)
                               : 0)
                }
                Spacer(minLength: 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
    }

    /// The three bands of a disk's bar, each with what it means.
    private var capacityRows: [Tip.Row] {
        [Tip.Row(color: Palette.used(scheme), loc[.inUse], loc[.tipBarUsed]),
         Tip.Row(color: Palette.purgeable(scheme), loc[.purgeable], loc[.tipBarPurgeable]),
         Tip.Row(color: Palette.free(scheme), loc[.free], loc[.tipBarFree])]
    }

    /// What the three colours of a disk's bar mean, said once above them.
    private var capacityKey: some View {
        HStack(spacing: 10) {
            ForEach([(Palette.used(scheme), loc[.inUse]),
                     (Palette.purgeable(scheme), loc[.purgeable]),
                     (Palette.free(scheme), loc[.free])], id: \.1) { item in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(item.0).frame(width: 8, height: 8)
                    Text(item.1).font(.system(size: 9)).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The same shape as a disk row, because a disk and a folder are the same
    /// kind of thing here. It ticks, it unticks, and the × forgets it — three
    /// separate ideas that used to be one button.
    private func folderRow(_ path: String) -> some View {
        let covered = model.coveringTarget(path)
        let on = model.isTargeted(folder: path)
        return HStack(spacing: 9) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(on ? AnyShapeStyle(covered == nil ? Color.accentColor : Color.secondary)
                                    : AnyShapeStyle(.tertiary))
            Image(systemName: "folder.fill")
                .foregroundStyle(FileCategory.folder.color(scheme))
            Text(path).font(.system(size: 11, weight: on ? .medium : .regular))
                .lineLimit(1).truncationMode(.head)
            Spacer(minLength: 8)
            // Says why the tick will not move rather than letting the click
            // appear to do nothing.
            Text(covered == nil ? "" : loc[.alreadyCovered])
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .lineLimit(1)
            Button { model.forgetFolder(path) } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain).tip(loc[.forgetFolder])
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(folder: path) }
        .tip(covered.map { loc.coveredBy($0) } ?? "")
    }

    private var emptyFolders: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.badge.plus").font(.system(size: 12))
                .foregroundStyle(.tertiary)
            Text(loc[.dropFolders]).font(.system(size: 11)).foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    /// Keeps its old 34 points when there is nothing to say, so the screen
    /// does not jump when a note arrives, and grows with the notes up to a cap:
    /// each one is a folder that will not be measured and why, and a reason
    /// cut off below the fold is a folder silently missing from the total.
    private var skipped: some View {
        GrowingScroller(minHeight: 34, cap: 120, renderMode: model.renderMode) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(model.rejectedRoots.enumerated()), id: \.offset) { _, item in
                    Label(loc.rejectedNote(item.path, loc.rejectionReason(item.reason)),
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .tip(item.path)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Actions

    private var actions: some View {
        // "Whole disk" only when the one target is a disk: one folder ticked
        // on its own — the home folder, say — is one location.
        let wholeDisk = model.scanTargets.count == 1
            && model.volumes.contains { $0.path == model.scanTargets[0] }
        return Button(wholeDisk ? loc[.scanWholeDisk] : loc.scanLocations(model.scanTargets.count)) {
            model.scan()
        }
        .keyboardShortcut(.defaultAction).controlSize(.large)
        .disabled(!model.canScan)
        .frame(width: 240)
        .tip(loc[.tipScan], "", effect: .safe(loc[.tipScanEffect]))
    }

    private var accessWarning: some View {
        VStack(spacing: 6) {
            Label(loc[.fdaWarning], systemImage: "lock.fill")
                .font(.callout).foregroundStyle(Palette.warning(scheme))
            Button(loc[.openPrivacy]) { FileActions.openFullDiskAccessSettings() }
                .controlSize(.small)
        }
    }
}

/// A list as tall as what it holds, between `minHeight` and `cap`, that
/// scrolls only once it would pass the cap.
///
/// For the lists read at the moment of deciding — warnings before Apply, the
/// reasons a folder was skipped — where a fixed-height scroller showed the
/// first few lines and hid the rest without saying so. A plain ScrollView
/// cannot do this: it takes whatever height it is offered, whatever it holds.
struct GrowingScroller<Content: View>: View {
    var minHeight: CGFloat = 0
    let cap: CGFloat
    let renderMode: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HeightCap(minHeight: minHeight, cap: cap) {
            // The content as it is when it fits; the scroller only when not.
            ViewThatFits(in: .vertical) {
                content()
                // Offscreen there is no viewport, so this one clips instead.
                viewportScroller(renderMode: renderMode) { content() }
            }
        }
    }
}

/// Offers its one child no more than `cap` and takes the child's height,
/// held to at least `minHeight`. Without it the child would be offered the
/// whole column and a short list would still claim the cap.
private struct HeightCap: Layout {
    let minHeight: CGFloat
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return CGSize(width: 0, height: minHeight) }
        let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: cap))
        return CGSize(width: proposal.width ?? size.width,
                      height: min(cap, max(minHeight, size.height)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
