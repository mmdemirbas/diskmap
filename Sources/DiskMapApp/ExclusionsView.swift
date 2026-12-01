import DiskMapCore
import SwiftUI

/// Folders the app must never propose removing.
///
/// Deliberately not applied to the scan. Excluding a folder from measurement
/// would quietly make every total on screen wrong, and a disk tool that lies
/// about its numbers to be convenient is worse than one that suggests something
/// you did not want.
struct ExclusionsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var loc = L10n.shared
    @State private var confirmingClear = false

    /// From the window, the way the Trash review sizes itself: a long list
    /// gets the room the window has rather than a fixed dozen rows. Measured
    /// from the main window, which the sheet itself never is.
    private static var size: CGSize {
        let window = NSApp?.mainWindow?.contentView?.bounds.size ?? CGSize(width: 1200, height: 800)
        return CGSize(width: max(620, min(900, window.width - 160)),
                      height: max(440, window.height - 80))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(loc[.exclusions]).font(.system(size: 15, weight: .semibold))
                Text(loc[.exclusionsExplained])
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 12)
            Divider()

            if model.excludedPaths.isEmpty {
                Text(loc[.noExclusions]).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                viewportScroller(renderMode: model.renderMode) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.excludedPaths, id: \.self) { path in row(path) }
                    }
                }
            }

            Divider()
            HStack(spacing: 10) {
                Button(loc[.addExclusion]) { model.chooseExclusion() }
                Button(loc[.removeAllExclusions]) { confirmingClear = true }
                    .disabled(model.excludedPaths.isEmpty)
                Spacer()
                Button(loc[.close]) { model.showExclusions = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        // Asks first: the list was built one folder at a time, and emptying
        // it makes every one of them a candidate for the Trash again.
        .confirmationDialog(loc[.exclusionsClearTitle], isPresented: $confirmingClear,
                            titleVisibility: .visible) {
            Button(loc[.removeAllExclusions], role: .destructive) { model.excludedPaths = [] }
            Button(loc[.cancel], role: .cancel) {}
        } message: {
            Text(loc.exclusionsClearBody(model.excludedPaths.count))
        }
    }

    private func row(_ path: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "nosign").font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(width: 14)
            Text(path).font(.system(size: 11)).lineLimit(1).truncationMode(.head)
                .tip(path)
            Spacer(minLength: 6)
            Button(loc[.removeExclusion]) { model.unexclude(path) }
                .controlSize(.small).buttonStyle(.borderless)
        }
        .padding(.horizontal, 18).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Divider() }
        .contentShape(Rectangle())
        .contextMenu {
            Button(loc[.copyPath]) {
                FileActions.copyToPasteboard(path)
                model.toast = loc[.pathCopied]
            }
        }
    }
}
