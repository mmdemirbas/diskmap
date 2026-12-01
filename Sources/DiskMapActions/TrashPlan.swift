import Foundation
import DiskMapScan

public struct TrashCandidate: Sendable, Identifiable {
    public var id: Int32 { node }
    public let node: Int32
    public let path: String
    public let name: String
    public let bytes: Int64
    public let isDirectory: Bool
    public let itemCount: Int
    /// Set when the deletion will propagate to a sync service, not just here.
    public let syncProvider: String?
    /// What the plan saw, for the check made against the disk at the moment
    /// of acting: the length (below zero for a folder) and the date. Carried
    /// with the plan rather than read from the tree at the click, because the
    /// tree follows the disk and would agree with a file rewritten since.
    public let length: Int64
    public let modified: Int32
}

public struct TrashPlan: Sendable {
    public var items: [TrashCandidate] = []
    /// Left out because a folder above them is already in the plan; trashing
    /// the folder takes them anyway.
    public var coveredByAnAncestor: Int = 0
    /// Left out because the tree says they are already gone.
    public var alreadyGone: Int = 0
    /// Left out because the user put them on the never-touch list.
    public var excluded: Int = 0
    public var bytes: Int64 = 0
    public var synced: [TrashCandidate] { items.filter { $0.syncProvider != nil } }
    public var isEmpty: Bool { items.isEmpty }
}

/// Reasons the planner will not produce a plan. Every one of them is a case
/// where carrying on could destroy something the user cannot get back.
public enum TrashRefusal: Error, Sendable, Equatable {
    case nothingSelected
    /// The app called these copies of each other. Removing all of them leaves
    /// nothing, which is never what "delete the duplicates" meant.
    case wouldRemoveEveryCopy(String)
    /// A folder the whole scan is rooted at.
    case includesAScanRoot(String)
    /// Should be impossible from the UI, and is checked anyway: the planner
    /// will not hand back a path it cannot show is inside what was scanned.
    case outsideTheScannedTree(String)
    /// A folder macOS itself depends on: `/System`, an account's home folder,
    /// its Library, its Documents. Only the folder itself is refused; what is
    /// inside can still go, and that is where the space is.
    case macOSDependsOnIt(String)
    /// The volume holding these has no Trash — a network share, typically —
    /// and this app never deletes outright, so nothing there can be removed.
    /// Said before the confirmation rather than after it. Carries the
    /// volume's name.
    case noTrashOnVolume(String)
}

public struct ReviewMember: Sendable, Identifiable {
    public var id: Int32 { node }
    public let node: Int32
    public let path: String
    public let name: String
    public let bytes: Int64
    public let isDirectory: Bool
    public let itemCount: Int
    public let syncProvider: String?
    /// When it was last changed, for "keep the newest of each".
    public let modified: Int32
}

/// One decision the user is being asked to make.
///
/// For copies that is the whole group — every copy, kept and removed alike —
/// because "delete this one" is not a judgement anybody can make without seeing
/// which one survives. For everything else it is a single item standing alone.
public struct ReviewGroup: Sendable, Identifiable {
    public let id: Int64
    public let name: String
    public let members: [ReviewMember]
    /// True when at least one member has to survive.
    public let isCopyGroup: Bool
}

/// Turns a set of selected nodes into an explicit list of what would be
/// trashed — or a refusal.
///
/// This lives in the core, away from the interface, because it is where the
/// rules that protect the user's data belong. A checkbox that is hard to tick
/// by accident is worth having; a rule that a test can prove is worth more.
public enum TrashPlanner {
    /// Folders the system or an account cannot do without, by their shown
    /// path. Moving one to the Trash is undoable, but only if what broke is
    /// not the thing needed to undo it — the Finder refuses most of these
    /// for the same reason. Exact matches only: a scan of the home folder can
    /// still clear out everything inside Library or Downloads.
    public static func macOSDependsOn(_ path: String) -> Bool {
        if systemFolders.contains(path) { return true }
        let parts = path.split(separator: "/")
        guard parts.first == "Users" else { return false }
        switch parts.count {
        case 2: return true   // an account's home folder, or /Users/Shared
        case 3: return homeFolders.contains(String(parts[2]))
        case 4: return parts[2] == "Library" && libraryFolders.contains(String(parts[3]))
        default: return false
        }
    }

    private static let systemFolders: Set<String> = [
        "/", "/System", "/System/Volumes/Data", "/Library", "/Applications", "/Users", "/Volumes",
        "/usr", "/bin", "/sbin", "/private", "/etc", "/var", "/tmp", "/cores", "/dev",
    ]
    private static let homeFolders: Set<String> = [
        "Library", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public",
    ]
    /// Where the account keeps its passwords, its iCloud Drive, other cloud
    /// drives, and every sandboxed app's data and settings.
    private static let libraryFolders: Set<String> = [
        "Keychains", "Mobile Documents", "CloudStorage", "Containers", "Group Containers",
        "Application Support", "Preferences",
    ]

    public static func plan(store: NodeStore,
                            selected: Set<Int32>,
                            groups: [[Int32]] = [],
                            syncRoots: SyncRoots = SyncRoots(roots: []),
                            excluded: [String] = [],
                            macOSDependsOn: (String) -> Bool = TrashPlanner.macOSDependsOn,
                            volumeWithoutTrash: ([URL]) -> String? = FileActions.volumeWithoutTrash)
        -> Result<TrashPlan, TrashRefusal> {
        guard !selected.isEmpty else { return .failure(.nothingSelected) }

        // A firmlinked tree stores one form of a path and shows another, so
        // containment is checked against both spellings of every root.
        var rootForms = Set<String>()
        for root in store.roots {
            rootForms.insert(root)
            rootForms.insert(Firmlinks.displayPath(root))
        }

        var plan = TrashPlan()
        var resolved: [(node: Int32, path: String)] = []

        // A relist rebuilds a folder's children under new ids. A tick made
        // before one refers to the old id, and "already gone" is the wrong
        // thing to say about a file that is still there.
        let selected = Set(selected.map(store.current))
        let groups = groups.map { $0.map(store.current) }

        for node in selected.sorted() {
            guard node != 0 else { return .failure(.includesAScanRoot(store.path(0))) }
            guard node > 0, node < Int32(store.count) else { plan.alreadyGone += 1; continue }
            guard !store.isGone(node) else { plan.alreadyGone += 1; continue }
            let path = store.path(node)
            if rootForms.contains(path) { return .failure(.includesAScanRoot(path)) }
            if macOSDependsOn(path) { return .failure(.macOSDependsOnIt(path)) }
            // A path on the never-touch list is dropped rather than refused:
            // the rest of a selection is still perfectly actionable.
            if touchesNeverTouch(path, excluded) { plan.excluded += 1; continue }
            guard path.hasPrefix("/"), !path.contains("/../"),
                  rootForms.contains(where: { RootSet.isInside(path, $0) }) else {
                return .failure(.outsideTheScannedTree(path))
            }
            resolved.append((node, path))
        }
        guard !resolved.isEmpty else { return .success(plan) }

        // Shortest path first, so a folder is seen before anything inside it.
        resolved.sort { $0.path.count == $1.path.count ? $0.path < $1.path : $0.path.count < $1.path.count }
        var keep: [(node: Int32, path: String)] = []
        for item in resolved {
            if keep.contains(where: { RootSet.isInside(item.path, $0.path) && item.path != $0.path }) {
                plan.coveredByAnAncestor += 1
                continue
            }
            keep.append(item)
        }

        // The invariant that matters most: whatever else happens, something the
        // app called a copy must still exist afterwards. A member counts as
        // surviving only if it is neither selected nor sitting inside a folder
        // that is — selecting one copy and the other copy's parent folder would
        // otherwise wipe out both.
        //
        // A member that stays while something inside it goes is only a copy
        // of what is left in it. It still counts when everything taken from it
        // has a surviving copy of its own in some other group; otherwise the
        // thing taken may have been the last of its kind.
        let living = groups.filter { $0.count > 1 }
        var verdict: [Int32: Bool] = [:]
        func survives(_ member: Int32) -> Bool {
            if let known = verdict[member] { return known }
            verdict[member] = false   // a cycle proves nothing
            guard member > 0, member < Int32(store.count), !store.isGone(member) else { return false }
            let memberPath = store.path(member)
            if keep.contains(where: { RootSet.isInside(memberPath, $0.path) }) { return false }
            for taken in keep where RootSet.isInside(taken.path, memberPath) {
                let covered = living.contains { group in
                    group.contains(taken.node)
                        && group.contains { $0 != taken.node && survives($0) }
                }
                if !covered { return false }
            }
            verdict[member] = true
            return true
        }
        for group in living {
            let survivors = group.filter(survives)
            if survivors.isEmpty {
                let name = group.first.map { store.name($0) } ?? ""
                return .failure(.wouldRemoveEveryCopy(name))
            }
        }

        if let volume = volumeWithoutTrash(keep.map { store.url($0.node) }) {
            return .failure(.noTrashOnVolume(volume))
        }

        // A file with several names is freed only when every name goes. The
        // scan gave its bytes to one of them; trashing that one alone frees
        // nothing while another name still holds them.
        struct Inode: Hashable { let device: Int32; let id: UInt64 }
        var names: [Inode: (links: Int, going: [Int32])] = [:]
        for item in keep where !store.isDirectory(item.node) {
            var info = stat()
            guard store.pathBytes(item.node).withCString({ lstat($0, &info) }) == 0,
                  info.st_nlink > 1, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let key = Inode(device: info.st_dev, id: UInt64(info.st_ino))
            names[key, default: (Int(info.st_nlink), [])].going.append(item.node)
        }
        let freesNothing = Set(names.values.filter { $0.going.count < $0.links }.flatMap(\.going))

        for item in keep {
            let isDir = store.isDirectory(item.node)
            let bytes = freesNothing.contains(item.node) ? 0 : store.totalPhysical[Int(item.node)]
            plan.items.append(TrashCandidate(
                node: item.node, path: item.path, name: store.name(item.node),
                bytes: bytes, isDirectory: isDir,
                itemCount: isDir ? store.children(item.node).count : 0,
                syncProvider: syncRoots.provider(for: item.path),
                length: isDir ? -1 : store.totalLogical[Int(item.node)],
                modified: store.mtime[Int(item.node)]))
            plan.bytes += bytes
        }
        plan.items.sort { $0.bytes > $1.bytes }
        return .success(plan)
    }

    /// Everything the selection touches, arranged as decisions rather than as
    /// a list of victims. A group appears in full as soon as one of its members
    /// is selected, so what stays is on screen next to what goes.
    public static func review(store: NodeStore, selected: Set<Int32>,
                              groups: [[Int32]] = [],
                              syncRoots: SyncRoots = SyncRoots(roots: []),
                              excluded: [String] = []) -> [ReviewGroup] {
        var out: [ReviewGroup] = []
        var accounted = Set<Int32>()

        for group in groups where group.count > 1 && group.contains(where: selected.contains) {
            let members = group.compactMap { member(store, $0, syncRoots) }
            guard members.count > 1 else { continue }
            for m in members { accounted.insert(m.node) }
            out.append(ReviewGroup(id: key(members.map(\.node)),
                                   name: members[0].name, members: members,
                                   isCopyGroup: true))
        }

        for node in selected.sorted() where !accounted.contains(node) {
            guard let only = member(store, node, syncRoots),
                  !touchesNeverTouch(only.path, excluded) else { continue }
            out.append(ReviewGroup(id: key([node]), name: only.name,
                                   members: [only], isCopyGroup: false))
        }

        // Biggest decision first, measured by what removing the extras frees.
        out.sort { weight($0, selected) > weight($1, selected) }
        return out
    }

    /// On the never-touch list, or a folder holding something that is:
    /// trashing a folder takes everything in it.
    static func touchesNeverTouch(_ path: String, _ excluded: [String]) -> Bool {
        excluded.contains { RootSet.isInside(path, $0) || RootSet.isInside($0, path) }
    }

    private static func weight(_ group: ReviewGroup, _ selected: Set<Int32>) -> Int64 {
        group.members.filter { selected.contains($0.node) }.reduce(0) { $0 + $1.bytes }
    }

    private static func member(_ store: NodeStore, _ node: Int32,
                               _ syncRoots: SyncRoots) -> ReviewMember? {
        guard node > 0, node < Int32(store.count), !store.isGone(node) else { return nil }
        let path = store.path(node)
        let isDir = store.isDirectory(node)
        return ReviewMember(node: node, path: path, name: store.name(node),
                            bytes: store.totalPhysical[Int(node)], isDirectory: isDir,
                            itemCount: isDir ? store.children(node).count : 0,
                            syncProvider: syncRoots.provider(for: path),
                            modified: store.mtime[Int(node)])
    }

    /// A group is identified by the set it holds, not by any one member: the
    /// same folder can appear in more than one group.
    public static func key(_ nodes: [Int32]) -> Int64 {
        nodes.sorted().reduce(Int64(bitPattern: 0xcbf2_9ce4_8422_2325)) {
            ($0 ^ Int64($1)) &* 0x100_0000_01b3
        }
    }

}
