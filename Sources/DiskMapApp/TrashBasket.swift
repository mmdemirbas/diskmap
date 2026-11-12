import SwiftUI

/// A row's tick for the Trash.
///
/// The same box in every list that has one — copies, the files table, the
/// largest files — because they all feed one list, and a tick that looked or
/// behaved differently from screen to screen would be a different promise on
/// each. A row that cannot be ticked is greyed and says why on hover, rather
/// than taking the click and being refused later.
struct TrashTick: View {
    let state: (ticked: Bool, refusal: String?)
    var onTap: () -> Void
    @ObservedObject private var loc = L10n.shared

    /// Wider than the glyph. The box was a 13pt target in a list worked
    /// through row by row.
    static let width: CGFloat = 20

    var body: some View {
        let blocked = state.refusal != nil
        Image(systemName: state.ticked ? "checkmark.square.fill" : "square")
            .font(.system(size: 11))
            .foregroundStyle(blocked ? AnyShapeStyle(.quaternary)
                                     : AnyShapeStyle(state.ticked ? Color.accentColor : Color.secondary))
            .frame(width: Self.width, height: Self.width)
            .contentShape(Rectangle())
            .onTapGesture { if !blocked { onTap() } }
            .tip(state.refusal ?? loc[.tipTicksOnly])
    }
}

/// What is ticked, what it comes to, and the way on.
///
/// Under the whole window rather than inside one tool: the ticks are one list
/// whichever screen made them, and a list that is headed for the Trash should
/// not be something you have to go back to another tab to see. It is only
/// there while something is ticked, so nothing carries a delete button while
/// you are only reading.
struct TrashBasketBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var loc = L10n.shared

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.square.fill")
                .font(.system(size: 11)).foregroundStyle(Color.accentColor)
            Text(loc.selectedForRemoval(model.checked.count, shortBytes(model.checkedBytes)))
                .font(.system(size: 11, weight: .medium))
            Spacer(minLength: 4)
            Button(loc[.clearSelection]) { model.clearChecked() }
                .controlSize(.small).buttonStyle(.borderless)
                .tip(loc[.tipClearTicks])
            Button(loc[.moveSelectedToTrash]) { model.requestBulkTrash() }
                .controlSize(.small)
                .tip(loc[.moveSelectedToTrash], loc[.tipBulkTrash],
                     effect: .caution(loc[.tipTrashEffect]))
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
