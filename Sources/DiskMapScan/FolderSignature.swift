import Foundation

public struct FolderMatch: Sendable, Identifiable {
    public var id: Int32 { nodes.first ?? -1 }
    /// The folders that match each other.
    public var nodes: [Int32]
    /// Physical size of the smallest copy.
    public var bytes: Int64
    /// For an exact match, what deleting all but one copy would free. For a
    /// partial one, the bytes the folders hold in common.
    public var reclaimable: Int64
    /// Every name and size below the folder matches, recursively.
    public var exact: Bool
    public var sharedItems: Int
    public var comparedItems: Int
    /// Bytes of one copy held by files that share their blocks with others
    /// (APFS clones). Left out of `reclaimable`: removing a clone frees what
    /// is its alone, and a folder duplicated in the Finder is all clones.
    public var cloned: Int64 = 0
}

/// Folders that hold the same thing.
///
/// A folder is reduced to a hash of everything below it: each file contributes
/// its name and byte length, each folder the combined hash of its children. A
/// folder's own name is left out, so a renamed copy still matches. Children
/// combine commutatively because directory order is not stable between two
/// copies of the same tree.
///
/// Two folders with the same hash hold the same names at the same sizes in the
/// same shape. That is a much stronger signal than two files matching, and it
/// still costs no disk reads — but it is still not proof, because content is
/// never compared. `DeepVerify` is the answer to that question, and it only
/// runs when asked.
///
/// Folders that share most but not all of their children are reported too,
/// which is the case that matters in practice: two copies of a photo library
/// where one has a few more pictures in it.
public enum FolderMatches {
    /// splitmix64's finalizer. Cheap, and it avalanches well enough that
    /// summing children does not lose information.
    @inline(__always) public static func mix(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// One hash per node, children before parents.
    ///
    /// The obvious loop — count-1 down to 0 — works only while every child sits
    /// at a higher index than its parent, which is true of a fresh scan and
    /// false the moment a live update runs: relisting a folder appends a new
    /// node for it and re-points the untouched subtree, whose children keep
    /// their old, lower indices. Hashing those parents before their children
    /// gave every reattached folder the same hash, which reads as a flood of
    /// identical folders that are not identical.
    ///
    /// Pre-order is correct whatever the indices look like, because a parent is
    /// always emitted before its children; walking it backwards is therefore a
    /// valid post-order.
    public static func evaluationOrder(_ store: NodeStore) -> [Int32] {
        var order = [Int32]()
        order.reserveCapacity(store.count)
        var stack: [Int32] = [0]
        while let node = stack.popLast() {
            order.append(node)
            // A cycle would mean a folder reachable from itself. It cannot
            // happen, and if it ever did this would hang the app rather than
            // return a wrong answer, so it is cheap to refuse.
            if order.count > store.count { return order }
            for child in store.children(node) { stack.append(child) }
        }
        return order
    }

    /// What a leaf holds, for hashing: its length, or for a symlink the path
    /// it points at.
    ///
    /// A link holds a path, not bytes, so hashing its length says only how
    /// long that path is. `current -> releases/2026-01` and
    /// `current -> releases/2026-02` are the same length, which is the
    /// ordinary shape of a deploy tree rather than a corner case — and two
    /// backups differing only in which release is live were offered as copies
    /// of each other. The deep check could not contradict it: it reads regular
    /// files, so it never opens a link.
    ///
    /// Shared with the folder comparison's own signatures, which differ from
    /// these in how they treat names, so that the two cannot drift apart on
    /// the one point where being wrong costs a file.
    public static func leafContent(_ store: NodeStore, _ id: Int32) -> UInt64 {
        guard store.flagSet(id).contains(.symlink) else {
            return mix(UInt64(bitPattern: store.totalLogical[Int(id)]))
        }
        // A link that cannot be read is like no other: nothing is known about
        // it, and two unknowns hashing equal would make their folders copies.
        guard let target = linkTarget(store, id) else {
            return mix(UInt64(bitPattern: Int64(id)) ^ 0xDEAD_11CC_DEAD_11CC)
        }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in target {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        // Salted, so a link can never hash equal to a file that happens to be
        // the length of the path it holds.
        return mix(hash ^ 0x5EED_C0DE_5EED_C0DE)
    }

    /// The bytes a link holds, or nil when it cannot be read.
    ///
    /// Bytes, like a name, and read with `readlink` on the link's own path
    /// bytes. Foundation took both as text: a target that is not UTF-8 —
    /// which APFS stores as given, though it refuses such a name — came back
    /// as an empty string, so two links pointing at different places were the
    /// same link; and a link whose own name is not UTF-8 was looked up by a
    /// path holding U+FFFD, which names nothing.
    public static func linkTarget(_ store: NodeStore, _ node: Int32) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = store.pathBytes(node).withCString { path in
            buffer.withUnsafeMutableBytes { out in
                readlink(path, out.baseAddress!.assumingMemoryBound(to: CChar.self), out.count)
            }
        }
        guard count >= 0 else { return nil }
        return Array(buffer.prefix(count))
    }

    public static func signatures(_ store: NodeStore,
                                  onProgress: MatchProgress.Report? = nil) -> [UInt64] {
        let span = Telemetry.begin("match.hash")
        defer { span.end(["nodes": .int(Int64(store.count))]) }
        var sig = [UInt64](repeating: 0, count: store.count)
        guard store.count > 0 else { return sig }
        let order = evaluationOrder(store)
        onProgress?(MatchProgress(phase: .signing, done: 0, total: order.count))
        store.nameBytes.withUnsafeBufferPointer { names in
            sig.withUnsafeMutableBufferPointer { out in
                for index in stride(from: order.count - 1, through: 0, by: -1) {
                    let id = order[index]
                    let i = Int(id)
                    // Every so often, not every node: this loop runs ten
                    // million times and a message per turn would cost more
                    // than the work it reports on.
                    if let onProgress, index & MatchProgress.every == 0 {
                        onProgress(MatchProgress(phase: .signing,
                                                 done: order.count - index,
                                                 total: order.count))
                    }
                    if store.isDirectory(id) {
                        var acc: UInt64 = 0
                        var kids: UInt64 = 0
                        for c in store.children(id) where !store.flagSet(c).contains(.removed) {
                            acc = acc &+ mix(out[Int(c)])
                            kids &+= 1
                        }
                        out[i] = kids == 0 ? 0 : mix(acc ^ (kids &* 0x9E37_79B9_7F4A_7C15))
                    } else {
                        // Folded, so two folders holding the same file under
                        // names a macOS volume cannot tell apart are still one
                        // folder twice.
                        let hash = NameKey.hash(names, offset: Int(store.nameOffset[i]),
                                                length: Int(store.nameLen[i]))
                        out[i] = mix(hash ^ leafContent(store, id))
                    }
                }
            }
        }
        return sig
    }

    public static func find(store: NodeStore, root: Int32,
                            minimumSize: Int64 = 50_000_000,
                            similarity: Double = 0.6,
                            limit: Int = 200,
                            precomputed: [UInt64]? = nil,
                            onProgress: MatchProgress.Report? = nil) -> [FolderMatch] {
        let span = Telemetry.begin("match.folders")
        let reused = precomputed?.count == store.count
        let sig = reused ? precomputed! : signatures(store, onProgress: onProgress)
        onProgress?(MatchProgress(phase: .folders, done: 0, total: 0))

        // Only folders big enough to be worth a decision are candidates. That
        // also drops the endless empty and near-empty directories, which would
        // otherwise all hash alike.
        var candidates: [Int32] = []
        var stack: [Int32] = [root]
        while let node = stack.popLast() {
            for child in store.children(node) where store.isDirectory(child) {
                let flags = store.flagSet(child)
                if flags.contains(.removed) { continue }
                stack.append(child)
                if store.totalPhysical[Int(child)] >= minimumSize, store.childCount[Int(child)] > 0 {
                    candidates.append(child)
                }
            }
        }
        guard candidates.count > 1 else {
            span.end(["candidates": .int(Int64(candidates.count)), "exact": .int(0),
                      "partial": .int(0), "hashesReused": .flag(reused)])
            return []
        }

        let clones = hasClones(store)
        var matches = exactGroups(store, sig, candidates, clones: clones)
        matches += similarPairs(store, sig, candidates, threshold: similarity,
                                exact: matches, clones: clones)
        span.end(["candidates": .int(Int64(candidates.count)),
                  "exact": .int(Int64(matches.filter(\.exact).count)),
                  "partial": .int(Int64(matches.filter { !$0.exact }.count)),
                  "hashesReused": .flag(reused)])
        return Array(matches.sorted { $0.reclaimable > $1.reclaimable }.prefix(limit))
    }

    // MARK: - Blocks shared with other files

    /// Whether any file in the tree shares its blocks. Most trees have none,
    /// and then nothing below needs to walk anything.
    public static func hasClones(_ store: NodeStore) -> Bool {
        let bit = NodeFlags.cloned.rawValue
        return store.flags.contains { $0 & bit != 0 }
    }

    /// The bytes at and below `node` counted for files that share blocks.
    public static func clonedBytes(_ store: NodeStore, below node: Int32) -> Int64 {
        var total: Int64 = 0
        var stack = [node]
        while let next = stack.popLast() {
            let flags = store.flagSet(next)
            if flags.contains(.removed) { continue }
            if store.isDirectory(next) { stack.append(contentsOf: store.children(next)) }
            else if flags.contains(.cloned) { total += store.totalPhysical[Int(next)] }
        }
        return total
    }

    // MARK: - Identical folders

    private static func exactGroups(_ store: NodeStore, _ sig: [UInt64],
                                    _ candidates: [Int32], clones: Bool) -> [FolderMatch] {
        var buckets: [UInt64: [Int32]] = [:]
        for node in candidates { buckets[sig[Int(node)], default: []].append(node) }
        let groups = buckets.values.filter { $0.count > 1 }

        var groupOf: [Int32: Int] = [:]
        for (index, group) in groups.enumerated() { for node in group { groupOf[node] = index } }

        return groups.enumerated().compactMap { index, group -> FolderMatch? in
            // Inside two identical folders every subfolder matches too. Report
            // the outermost one and drop the copies of it further down, but
            // only when the parents alone explain the whole group.
            var parentGroups = Set<Int>()
            var anyLoose = false
            for node in group {
                let parent = store.parent[Int(node)]
                if parent >= 0, let g = groupOf[parent], g != index { parentGroups.insert(g) }
                else { anyLoose = true }
            }
            if !anyLoose && parentGroups.count == 1 { return nil }

            let bytes = group.map { store.totalPhysical[Int($0)] }.min() ?? 0
            let items = Int(store.childCount[Int(group[0])])
            let cloned = clones
                ? min(bytes, group.map { clonedBytes(store, below: $0) }.max() ?? 0) : 0
            return FolderMatch(nodes: group.sorted { store.path($0) < store.path($1) },
                               bytes: bytes,
                               reclaimable: (bytes - cloned) * Int64(group.count - 1),
                               exact: true, sharedItems: items, comparedItems: items,
                               cloned: cloned)
        }
    }

    // MARK: - Folders that share most of their contents

    /// Compared by direct children only, which is enough because a child's hash
    /// already covers everything below it: one changed file deep in a subtree
    /// changes exactly one of these entries.
    private static func similarPairs(_ store: NodeStore, _ sig: [UInt64],
                                     _ candidates: [Int32], threshold: Double,
                                     exact: [FolderMatch], clones: Bool) -> [FolderMatch] {
        var exactGroupOf: [Int32: Int] = [:]
        for (index, match) in exact.enumerated() { for node in match.nodes { exactGroupOf[node] = index } }

        // Children of each candidate, sorted by hash, with the size that hash
        // stands for so a partial match can be priced.
        var contents: [[(hash: UInt64, bytes: Int64)]] = []
        contents.reserveCapacity(candidates.count)
        for node in candidates {
            var entries: [(UInt64, Int64)] = []
            for child in store.children(node) where !store.flagSet(child).contains(.removed) {
                entries.append((sig[Int(child)], store.totalPhysical[Int(child)]))
            }
            entries.sort { $0.0 < $1.0 }
            contents.append(entries)
        }

        // A hash shared by hundreds of folders is boilerplate, not evidence, so
        // it is not used to propose pairs. It still counts once a pair exists.
        var postings: [UInt64: [Int]] = [:]
        for (slot, entries) in contents.enumerated() {
            var last: UInt64 = 0
            for (index, entry) in entries.enumerated() where index == 0 || entry.hash != last {
                postings[entry.hash, default: []].append(slot)
                last = entry.hash
            }
        }

        var shared: [UInt64: Int] = [:]
        for list in postings.values where list.count > 1 && list.count <= 32 {
            for a in 0..<list.count {
                for b in (a + 1)..<list.count {
                    shared[UInt64(list[a]) << 32 | UInt64(list[b]), default: 0] += 1
                }
            }
        }

        var proposed: [(Int, Int, Int, Int64)] = []
        var pairKeys = Set<UInt64>()
        // Folders already known to be identical stand in for each other: if A
        // and B are the same folder, "A is like C" and "B is like C" are one
        // finding, not two.
        var seenClasses = Set<UInt64>()
        for (key, count) in shared.sorted(by: { $0.key < $1.key }) where count > 1 {
            let a = Int(key >> 32), b = Int(key & 0xFFFF_FFFF)
            let (items, bytes) = overlap(contents[a], contents[b])
            let union = contents[a].count + contents[b].count - items
            guard union > 0, Double(items) / Double(union) >= threshold else { continue }
            pairKeys.insert(pack(candidates[a], candidates[b]))
            let classA = Int32(exactGroupOf[candidates[a]].map { -1 - $0 } ?? Int(candidates[a]))
            let classB = Int32(exactGroupOf[candidates[b]].map { -1 - $0 } ?? Int(candidates[b]))
            guard seenClasses.insert(pack(classA, classB)).inserted else { continue }
            proposed.append((a, b, items, bytes))
        }

        return proposed.compactMap { a, b, items, bytes -> FolderMatch? in
            let left = candidates[a], right = candidates[b]
            // Already reported as identical.
            if let ga = exactGroupOf[left], ga == exactGroupOf[right] { return nil }
            // Their parents match, so this pair is a restatement of that.
            let pa = store.parent[Int(left)], pb = store.parent[Int(right)]
            if pa >= 0, pb >= 0 {
                if let ga = exactGroupOf[pa], ga == exactGroupOf[pb] { return nil }
                if pairKeys.contains(pack(pa, pb)) { return nil }
            }
            let compared = max(contents[a].count, contents[b].count)
            let smaller = min(store.totalPhysical[Int(left)], store.totalPhysical[Int(right)])
            let cloned = clones
                ? min(smaller, max(clonedBytes(store, below: left), clonedBytes(store, below: right))) : 0
            return FolderMatch(nodes: store.path(left) < store.path(right) ? [left, right] : [right, left],
                               bytes: smaller,
                               reclaimable: min(bytes, smaller - cloned), exact: false,
                               sharedItems: items, comparedItems: compared, cloned: cloned)
        }
    }

    private static func pack(_ a: Int32, _ b: Int32) -> UInt64 {
        let lo = UInt64(UInt32(bitPattern: min(a, b))), hi = UInt64(UInt32(bitPattern: max(a, b)))
        return hi << 32 | lo
    }

    /// Multiset intersection of two hash-sorted child lists.
    private static func overlap(_ left: [(hash: UInt64, bytes: Int64)],
                                _ right: [(hash: UInt64, bytes: Int64)]) -> (Int, Int64) {
        var i = 0, j = 0, items = 0, bytes: Int64 = 0
        while i < left.count && j < right.count {
            if left[i].hash == right[j].hash {
                items += 1
                bytes += min(left[i].bytes, right[j].bytes)
                i += 1; j += 1
            } else if left[i].hash < right[j].hash {
                i += 1
            } else {
                j += 1
            }
        }
        return (items, bytes)
    }
}

/// How far along a copy hunt is.
///
/// Finding copies is three passes over the whole tree and it takes as long as
/// it takes; what it should never do is take that long behind a spinner that
/// says nothing. A phase and a count is the difference between waiting and
/// waiting blindly.
public struct MatchProgress: Sendable, Equatable {
    public typealias Report = @Sendable (MatchProgress) -> Void

    public enum Phase: String, Sendable {
        /// Adding up the subtree, before any copy hunting starts.
        case measuring
        /// Hashing every folder's contents, the long one.
        case signing
        /// Grouping folders that hashed alike, and comparing the near misses.
        case folders
        /// The same question for individual files.
        case files
    }

    /// Report on one node in this many, as a mask. A message per node would
    /// cost more than the work being reported on.
    public static let every = 0xFFFF

    public var phase: Phase
    public var done: Int
    public var total: Int

    public init(phase: Phase, done: Int, total: Int) {
        self.phase = phase
        self.done = done
        self.total = total
    }

    /// Nil when the pass cannot say how much there is — which is honest, and
    /// draws as a bar that moves rather than one that fills.
    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, max(0, Double(done) / Double(total)))
    }
}
