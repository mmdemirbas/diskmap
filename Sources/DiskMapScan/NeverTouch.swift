import Foundation

/// The never-touch list: one spelling for its paths, and the one question
/// every screen and every planner asks of it.
///
/// The list holds paths a person picked — in a panel, by a drop, or saved by
/// an older version — and the tree holds paths the walk produced. The two
/// spell the same folder differently in three ways, and a comparison as text
/// misses each one silently, which on this list means a file the user said
/// never to touch going to the Trash:
///
/// - a symlink on the way: `/var` and `/tmp` are `/private/var` and
///   `/private/tmp`, and the tree is rooted at the resolved form;
/// - case, on a volume that ignores it;
/// - a firmlink: a scan of the startup disk walks the Data volume, so the tree
///   holds `/System/Volumes/Data/Users/...` where a panel says `/Users/...`.
///   `realpath` does not cross a firmlink, so resolving alone is not enough.
public enum NeverTouch {
    /// The spelling every comparison uses: resolved by `realpath` (symlinks,
    /// `.` and `..`, the case the disk holds), then a firmlinked folder's Data
    /// volume spelling turned into the one everything else uses.
    ///
    /// Asks the disk, so it is applied to the list once — where an entry comes
    /// in, and where a planner is handed one — never per node. A path that no
    /// longer exists keeps its spelling.
    public static func form(_ path: String) -> String {
        Firmlinks.displayPath(canonicalPath(path) ?? path)
    }

    /// The whole list in that spelling, without repeats.
    public static func forms(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.map(form).filter { seen.insert($0).inserted }
    }

    /// True when a path out of the tree is on the list, or is a folder holding
    /// something that is: trashing a folder takes everything in it.
    ///
    /// `excluded` must already be in `form`. The tree's own path needs no trip
    /// to the disk — the walk produced it from a resolved root — only the
    /// firmlink swap, which is text.
    public static func touches(_ path: String, _ excluded: [String]) -> Bool {
        guard !excluded.isEmpty else { return false }
        let path = Firmlinks.displayPath(path)
        return excluded.contains { RootSet.isInside(path, $0) || RootSet.isInside($0, path) }
    }

    /// True when a path out of the tree is on the list or inside something
    /// that is. Narrower than `touches`: it does not count a folder holding a
    /// never-touch path, so it answers "is this item itself protected", not
    /// "may this be trashed".
    public static func covers(_ path: String, _ excluded: [String]) -> Bool {
        guard !excluded.isEmpty else { return false }
        let path = Firmlinks.displayPath(path)
        return excluded.contains { RootSet.isInside(path, $0) }
    }
}
