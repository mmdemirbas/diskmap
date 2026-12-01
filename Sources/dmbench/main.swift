import DiskMapCore
import Darwin
import Foundation

func fmt(_ v: Int64) -> String { formatBytes(v) }

func cmdVolume() {
    for v in VolumeInfo.mountedVolumes() {
        print("\(v.name)  (\(v.path))")
        print("  capacity                 \(fmt(v.total))")
        print("  used                     \(fmt(v.used))   \(String(format: "%.1f%%", v.usedFraction * 100))")
        print("  free (real)              \(fmt(v.trueAvailable))")
        print("  free (what Finder says)  \(fmt(v.finderAvailable))")
        print("  purgeable  -> Finder overstates free space by \(fmt(v.purgeable))")
        let snaps = Snapshots.list(volume: v.path)
        if !snaps.isEmpty { print("  local snapshots          \(snaps.count)") }
        print("")
    }
}

/// Correctness gate: getattrlistbulk parsing is order-sensitive, so every field
/// is cross-checked against lstat for the same directory.
func cmdValidate(_ path: String) {
    guard let dir = opendir(path) else { print("cannot open \(path)"); exit(1) }
    var byName: [String: (UInt64, Int64, Int64, Bool)] = [:]
    while let ent = readdir(dir) {
        var nameBuf = ent.pointee.d_name
        let name = withUnsafeBytes(of: &nameBuf) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        if name == "." || name == ".." { continue }
        var st = stat()
        if lstat(path + "/" + name, &st) != 0 { continue }
        byName[name] = (UInt64(st.st_ino), st.st_size, Int64(st.st_blocks) * 512,
                        (st.st_mode & S_IFMT) == S_IFDIR)
    }
    closedir(dir)

    let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { print("cannot open \(path)"); exit(1) }
    var checked = 0, mismatches = 0, missing = 0
    var samples: [String] = []
    _ = BulkReader().enumerate(dirFD: fd) { e in
        let name = String(decoding: UnsafeRawBufferPointer(start: e.name, count: e.nameLen), as: UTF8.self)
        guard let ref = byName[name] else { missing += 1; return }
        checked += 1
        var bad: [String] = []
        if e.fileID != ref.0 { bad.append("inode \(e.fileID) != \(ref.0)") }
        if e.isDir != ref.3 { bad.append("type") }
        if !e.isDir && !e.isDataless {
            if e.logicalSize != ref.1 { bad.append("logical \(e.logicalSize) != \(ref.1)") }
            if e.physicalSize != ref.2 { bad.append("physical \(e.physicalSize) != \(ref.2)") }
        }
        if !bad.isEmpty {
            mismatches += 1
            if samples.count < 8 { samples.append("  \(name): \(bad.joined(separator: ", "))") }
        }
    }
    close(fd)
    print("validate \(path)")
    print("  entries cross-checked against lstat: \(checked)")
    print("  not seen by lstat:                   \(missing)")
    print("  mismatches:                          \(mismatches)")
    samples.forEach { print($0) }
    print(mismatches == 0 ? "  OK" : "  FAIL")
}

func cmdScan(_ paths: [String]) {
    let path = paths[0]
    var opts = ScanOptions(roots: paths)
    opts.threadCount = ProcessInfo.processInfo.environment["DM_THREADS"].flatMap(Int.init)
        ?? min(12, ProcessInfo.processInfo.activeProcessorCount)
    print("scanning \(paths.joined(separator: ", ")) with \(opts.threadCount) threads ...")

    let r = DiskScanner().scan(opts) { p in
        FileHandle.standardError.write("\r  \(p.nodes) nodes, \(p.directories) dirs, \(formatBytes(p.bytes))    ".data(using: .utf8)!)
    }
    FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!)

    for rejected in r.rejectedRoots {
        print("  skipped \(rejected.path): \(rejected.reason.explanation)")
    }
    let s = r.stats
    print("""
    elapsed            \(String(format: "%.2f s", s.elapsed))
    nodes              \(r.store.count)   (\(s.directories) dirs, \(s.files) files, \(s.symlinks) symlinks)
    rate               \(String(format: "%.0f", Double(r.store.count) / max(s.elapsed, 0.001))) entries/s
    physical (on disk) \(fmt(s.totalPhysical))
    logical (apparent) \(fmt(s.totalLogical))
    iCloud placeholder \(s.datalessCount) files, \(fmt(s.datalessLogical)) apparent but 0 on disk
    hardlink dupes     \(s.hardlinkDuplicates) extra links, \(fmt(s.hardlinkDuplicateLogical)) not double-counted
    clones             \(s.clonedFiles) files sharing blocks, \(fmt(s.cloneSharedBytes)) not double-counted
    compressed         \(s.compressedCount)
    unreadable dirs    \(s.unreadableDirectories)
    skipped mounts     \(s.skippedMountPoints)
    """)
    if !s.unreadableSamples.isEmpty {
        print("  e.g. " + s.unreadableSamples.prefix(4).joined(separator: "\n       "))
    }

    if let v = VolumeInfo.forPath(path) {
        let rec = Reconciliation(volumeUsed: v.used, scannedPhysical: s.totalPhysical,
                                 datalessLogical: s.datalessLogical,
                                 hardlinkDuplicateLogical: s.hardlinkDuplicateLogical,
                                 unreadableDirectories: s.unreadableDirectories,
                                 snapshotCount: Snapshots.list(volume: "/").count,
                                 scanRootIsWholeVolume: path == "/" || path == "/System/Volumes/Data")
        print("")
        print("reconciliation")
        if rec.comparesToVolume {
            print("  volume reports used   \(fmt(rec.volumeUsed))")
            print("  scan attributed       \(fmt(rec.scannedPhysical))")
            print("  unaccounted           \(fmt(rec.unaccounted))  (\(String(format: "%.1f%%", rec.unaccountedFraction * 100)))")
        } else {
            print("  scan attributed       \(fmt(rec.scannedPhysical))")
        }
        rec.explanations.forEach { print("  - \($0)") }
    }

    print("\nmemory")
    r.store.memoryReport().lines.forEach { print("  \($0)") }

    // Top 15 by bytes actually on disk.
    let st = r.store
    var idx = Array(0..<Int32(st.count))
    idx.sort { st.totalPhysical[Int($0)] > st.totalPhysical[Int($1)] }
    print("\nlargest directories")
    var shown = 0
    for i in idx where st.isDirectory(i) && shown < 12 {
        print("  \(fmt(st.totalPhysical[Int(i)]).padding(toLength: 11, withPad: " ", startingAt: 0))  \(st.path(i))")
        shown += 1
    }
    print("\nlargest files")
    shown = 0
    for i in idx where !st.isDirectory(i) && shown < 12 {
        print("  \(fmt(st.totalPhysical[Int(i)]).padding(toLength: 11, withPad: " ", startingAt: 0))  \(st.path(i))")
        shown += 1
    }
}

/// Times the duplicate pass on a real tree. It is a second walk over the
/// scanned nodes, so its cost is worth knowing separately from the scan.
func cmdDupes(_ paths: [String]) {
    let result = DiskScanner().scan(ScanOptions(roots: paths))
    let store = result.store
    let start = DispatchTime.now().uptimeNanoseconds
    let groups = Duplicates.find(store: store, root: 0, limit: 10_000)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9

    let reclaimable = groups.reduce(Int64(0)) { $0 + $1.reclaimable }
    print("duplicate candidates in \(paths.joined(separator: ", "))")
    print("  nodes scanned      \(result.stats.files + result.stats.directories)")
    print("  groups             \(groups.count)")
    print("  reclaimable        \(fmt(reclaimable))")
    print("  pass took          \(String(format: "%.2fs", elapsed))")
    print("\ntop groups")
    for group in groups.prefix(8) {
        print("  \(fmt(group.reclaimable).padding(toLength: 11, withPad: " ", startingAt: 0))"
              + "  \(group.nodes.count) x \(fmt(group.bytes))  \(group.name)")
    }

    let folderStart = DispatchTime.now().uptimeNanoseconds
    let signatures = FolderMatches.signatures(store)
    let hashed = DispatchTime.now().uptimeNanoseconds
    let folders = FolderMatches.find(store: store, root: 0, limit: 10_000, precomputed: signatures)
    let folderEnd = DispatchTime.now().uptimeNanoseconds
    let folderElapsed = Double(folderEnd - folderStart) / 1e9
    // What the copies screen shows on top: every extra copy, nothing counted twice.
    let total = Duplicates.reclaimable(store: store, folders: folders, files: groups)
    let totalElapsed = Double(DispatchTime.now().uptimeNanoseconds - folderEnd) / 1e9
    print("\nfolder matches")
    print("  exact              \(folders.filter(\.exact).count)")
    print("  partial            \(folders.filter { !$0.exact }.count)")
    print("  reclaimable        \(fmt(folders.reduce(Int64(0)) { $0 + $1.reclaimable }))")
    print("  pass took          \(String(format: "%.2fs", folderElapsed))"
          + "  (hashing \(String(format: "%.2fs", Double(hashed - folderStart) / 1e9)),"
          + " matching \(String(format: "%.2fs", Double(folderEnd - hashed) / 1e9)))")
    print("  all copies         \(fmt(total)), counted in \(String(format: "%.3fs", totalElapsed))")
    for match in folders.prefix(10) {
        let shape = match.exact ? "identical"
            : "\(match.sharedItems)/\(match.comparedItems) shared"
        print("  \(fmt(match.reclaimable).padding(toLength: 11, withPad: " ", startingAt: 0))"
              + "  \(match.nodes.count) x \(fmt(match.bytes))  \(shape)")
        for node in match.nodes.prefix(3) { print("      \(store.path(node))") }
    }

    // The same passes again on the tree already in memory, timed by the CPU
    // this thread spent rather than by the clock: on a machine loaded by other
    // work the clock mostly measures waiting. The least of five is the cost.
    func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
    var best = (hash: Double.infinity, match: Double.infinity, total: Double.infinity)
    var again: [FolderMatch] = []
    for _ in 0..<5 {
        let t0 = cpu()
        let sig = FolderMatches.signatures(store)
        let t1 = cpu()
        again = FolderMatches.find(store: store, root: 0, limit: 10_000, precomputed: sig)
        let t2 = cpu()
        _ = Duplicates.reclaimable(store: store, folders: again, files: groups)
        let t3 = cpu()
        best = (min(best.hash, t1 - t0), min(best.match, t2 - t1), min(best.total, t3 - t2))
    }
    print(String(format: "\nleast CPU of 5 in memory: hashing %.3fs, matching %.3fs, all copies %.3fs",
                 best.hash, best.match, best.total))
    // Work that does not depend on the machine: the nodes a walk per matched
    // folder visits, against the nodes of the whole tree that one pass visits.
    var perFolder = 0
    for match in again {
        for node in match.nodes {
            var stack = [node]
            while let n = stack.popLast() {
                perFolder += 1
                if store.isDirectory(n) { stack.append(contentsOf: store.children(n)) }
            }
        }
    }
    let symlinks = store.flags.reduce(0) { $0 + ($1 & NodeFlags.symlink.rawValue != 0 ? 1 : 0) }
    print("  nodes a walk per matched folder visits \(perFolder), the tree \(store.count);"
          + " symlinks \(symlinks)")
}

/// End-to-end check of the deep path: plan two or more real folders, read every
/// byte, and say whether they are the same.
/// The same comparison twice: once walking both folders, once reading them out
/// of a scan that already covers them. Prints both times and asserts the two
/// answers agree, because a shared scan that is faster and different is worse
/// than no sharing at all.
func cmdCompareReuse(_ left: String, _ right: String) {
    let parent = (left as NSString).deletingLastPathComponent
    print("scanning \(parent) once ...")
    let started = Date()
    let scanned = DiskScanner().scan(ScanOptions(rootPath: parent))
    print(String(format: "  scan          %6.2f s   %d nodes",
                 Date().timeIntervalSince(started), scanned.store.count))

    let store = scanned.store
    for side in [left, right] {
        switch ScanReuse.offer(store, folder: side, watching: true) {
        case .success(let r): print("  offer \((side as NSString).lastPathComponent): \(r.store.count) nodes")
        case .failure(let why): print("  offer \((side as NSString).lastPathComponent): refused, \(why.rawValue)")
        }
    }
    let supplier: FolderDiff.Supplier = { folder in
        try? ScanReuse.offer(store, folder: folder, watching: true).get()
    }

    func run(_ label: String, _ reuse: FolderDiff.Supplier?) -> FolderComparison? {
        let t = Date()
        guard case .success(let c) = FolderDiff.compare(left: left, right: right,
                                                        alreadyScanned: reuse) else {
            print("  \(label): refused"); return nil
        }
        print(String(format: "  %-13s %6.2f s   %d entries, %d identical, %d differing",
                     (label as NSString).utf8String!, Date().timeIntervalSince(t),
                     c.entries.count, c.summary.identical, c.summary.differing))
        return c
    }

    let walked = run("from disk", nil)
    let reused = run("from scan", supplier)
    guard let walked, let reused else { return }
    let a = walked.summary, b = reused.summary
    var mismatches: [String] = []
    func check(_ what: String, _ x: Int, _ y: Int) { if x != y { mismatches.append("\(what) \(x) vs \(y)") } }
    func checkBytes(_ what: String, _ x: Int64, _ y: Int64) { if x != y { mismatches.append("\(what) \(x) vs \(y)") } }
    check("identical", a.identical, b.identical)
    check("differing", a.differing, b.differing)
    check("onlyLeft", a.onlyLeft, b.onlyLeft)
    check("onlyRight", a.onlyRight, b.onlyRight)
    check("typeClashes", a.typeClashes, b.typeClashes)
    check("dataless", a.datalessItems, b.datalessItems)
    check("ignored", a.ignored, b.ignored)
    checkBytes("identicalBytes", a.identicalBytes, b.identicalBytes)
    checkBytes("differingBytes", a.differingBytes, b.differingBytes)
    checkBytes("onlyLeftBytes", a.onlyLeftBytes, b.onlyLeftBytes)
    checkBytes("onlyRightBytes", a.onlyRightBytes, b.onlyRightBytes)
    if walked.entries.map(\.name) != reused.entries.map(\.name) { mismatches.append("entry names") }
    if walked.entries.map(\.kind) != reused.entries.map(\.kind) { mismatches.append("entry kinds") }
    print(mismatches.isEmpty ? "  answers agree"
                             : "  ANSWERS DIFFER: " + mismatches.joined(separator: ", "))
}

func cmdVerify(_ paths: [String]) {
    guard paths.count > 1 else { print("usage: dmbench verify <path> <path> [path...]"); exit(1) }
    let parent = (paths[0] as NSString).deletingLastPathComponent
    let store = DiskScanner().scan(ScanOptions(roots: paths)).store
    let nodes = paths.compactMap { store.find(path: $0) }
    guard nodes.count == paths.count else { print("could not locate all paths under \(parent)"); exit(1) }

    let plan = DeepVerify.plan(store: store, nodes: nodes)
    print("verify \(paths.count) paths")
    print("  files              \(plan.files)")
    print("  to read            \(fmt(plan.bytes))")
    print("  skipped (iCloud)   \(plan.skipped)")

    let start = DispatchTime.now().uptimeNanoseconds
    let outcome = DeepVerify.run(plan)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    print("  read in            \(String(format: "%.1fs", elapsed))"
          + "  (\(fmt(Int64(Double(plan.bytes) / max(elapsed, 0.001))))/s)")
    print("  distinct contents  \(outcome.distinct)")
    print("  identical          \(outcome.identical)")
    for result in outcome.results {
        print("    \(result.digest.prefix(16))  \(store.path(result.node))")
    }
}

/// Finds folder matches under a path and verifies the largest one that fits a
/// read budget, which is the whole pipeline end to end on real data.
func cmdVerifyTop(_ path: String, budget: Int64) {
    let store = DiskScanner().scan(ScanOptions(rootPath: path)).store
    let matches = FolderMatches.find(store: store, root: 0, limit: 10_000)
    let plans = matches.map { ($0, $0.nodes.reduce(Int64(0)) { $0 + store.totalPhysical[Int($1)] }) }
    guard let (match, cost) = plans.filter({ $0.1 <= budget }).max(by: { $0.0.reclaimable < $1.0.reclaimable })
    else { print("no match under \(fmt(budget))"); exit(1) }

    print("verifying \(match.exact ? "an identical" : "a partial") match, \(fmt(cost)) to read")
    for node in match.nodes { print("  \(store.path(node))") }
    let plan = DeepVerify.plan(store: store, nodes: match.nodes)
    print("  files \(plan.files), skipped (iCloud) \(plan.skipped)")

    let start = DispatchTime.now().uptimeNanoseconds
    let outcome = DeepVerify.run(plan)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    print("  read \(fmt(plan.bytes)) in \(String(format: "%.1fs", elapsed))"
          + "  (\(fmt(Int64(Double(plan.bytes) / max(elapsed, 0.001))))/s)")
    print("  distinct contents \(outcome.distinct), identical \(outcome.identical),"
          + " unread \(outcome.unread)")
}

/// What the app has recorded about itself, across every run.
///
/// The point of accumulating is comparison over time: a scan that used to take
/// 66 s and now takes 90 s is a finding, and it is only visible if the old
/// number was written down when it happened.
func cmdMetrics(_ limit: Int) {
    let history = Telemetry.history()
    guard !history.isEmpty else {
        print("no records yet at \(Telemetry.logURL.path)")
        print("(set DISKMAP_METRICS=0 to turn recording off)")
        exit(0)
    }
    let sessions = Set(history.compactMap { $0.fields["s"] }).count
    print("\(history.count) records from \(sessions) runs")
    print("  \(history.first?.time ?? "") .. \(history.last?.time ?? "")")
    print("  \(Telemetry.logURL.path)")

    var byEvent: [String: [Double]] = [:]
    var counts: [String: Int] = [:]
    for record in history {
        counts[record.event, default: 0] += 1
        if let ms = record.ms { byEvent[record.event, default: []].append(ms) }
    }

    print("\nstage                    count      p50       p95       max")
    for event in counts.keys.sorted() {
        let name = event.rightPadded(22)
        guard var times = byEvent[event], !times.isEmpty else {
            print("  \(name) \(String(counts[event]!).leftPadded(7))        -         -         -")
            continue
        }
        times.sort()
        // Lower median, so two samples do not both report as the slower one.
        let p50 = times[(times.count - 1) / 2]
        let p95 = times[min(times.count - 1, Int(Double(times.count) * 0.95))]
        print("  \(name) \(String(counts[event]!).leftPadded(7))"
              + "\(ms(p50).leftPadded(9))\(ms(p95).leftPadded(10))\(ms(times.last!).leftPadded(10))")
    }

    // A relist that finds new folders scans each of them, so most "scan"
    // records are a handful of nodes. Those are noise in a list meant to show
    // how full scans behave over time.
    let scans = history.filter {
        $0.event == "scan" && (Int64($0.fields["nodes"] ?? "0") ?? 0) >= 1_000
    }
    if !scans.isEmpty {
        print("\nrecent full scans (\(counts["scan"]! - scans.count) smaller ones not shown)")
        for record in scans.suffix(limit) {
            let nodes = Int64(record.fields["nodes"] ?? "0") ?? 0
            let physical = Int64(record.fields["physical"] ?? "0") ?? 0
            let footprint = Int64(record.fields["footprint"] ?? "0") ?? 0
            let seconds = (record.ms ?? 0) / 1000
            let rate = seconds > 0 ? Double(nodes) / seconds : 0
            print("  \(record.time.prefix(19))  \(String(nodes).leftPadded(10)) nodes"
                  + "  \(fmt(physical).leftPadded(10))  \(String(format: "%.1fs", seconds).leftPadded(8))"
                  + "  \(String(format: "%.0f", rate).leftPadded(9))/s"
                  + "  rss \(fmt(footprint))")
        }
    }

    let problems = history.filter { $0.event.hasPrefix("problem.") }
    if !problems.isEmpty {
        print("\nproblems")
        var byKind: [String: Int] = [:]
        for p in problems { byKind[p.event, default: 0] += 1 }
        for (kind, count) in byKind.sorted(by: { $0.value > $1.value }) {
            print("  \(String(count).leftPadded(5)) x \(kind)")
        }
    }
}

private func ms(_ value: Double) -> String { String(format: "%.1f", value) }

extension String {
    func leftPadded(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
    /// Pads, never truncates: a clipped event name is a different event.
    func rightPadded(_ width: Int) -> String {
        count >= width ? self : self + String(repeating: " ", count: width - count)
    }
}

/// What the app would propose, printed and nothing more. Deletes nothing,
/// selects nothing, and exists so the suggestions can be sanity-checked
/// against a real disk before anyone is asked to act on them.
func cmdCleanup(_ path: String) {
    let store = DiskScanner().scan(ScanOptions(rootPath: path)).store
    let folders = FolderMatches.find(store: store, root: 0, limit: 10_000)
    let files = Duplicates.find(store: store, root: 0, limit: 10_000, insideMatched: folders)

    let start = DispatchTime.now().uptimeNanoseconds
    let found = Cleanup.suggest(store: store, root: 0,
                                folderCopies: folders.map(\.nodes),
                                fileCopies: files.map(\.nodes))
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9

    let actionable = found.filter { !$0.nodes.isEmpty }
    print("cleanup suggestions for \(path)")
    print("  pass took          \(String(format: "%.2fs", elapsed))")
    print("  could be freed     \(fmt(actionable.reduce(Int64(0)) { $0 + $1.bytes }))")
    print("")
    for suggestion in found {
        let safety = ["comes back", "a copy stays", "your call"][suggestion.safety.rawValue]
        print("  \(fmt(suggestion.bytes).leftPadded(10))  \(suggestion.kind.rawValue.rightPadded(18))"
              + "\(String(suggestion.itemCount).leftPadded(6)) items  [\(safety)]")
        // A few examples, so the proposal can be judged rather than trusted.
        for node in suggestion.nodes.sorted(by: { store.totalPhysical[Int($0)] > store.totalPhysical[Int($1)] }).prefix(3) {
            print("      \(fmt(store.totalPhysical[Int(node)]).leftPadded(9))  \(store.path(node))")
        }
    }
}

/// Records what a tree looks like now, so a later run has something to compare
/// against. Writes one small file and touches nothing else.
func cmdSnapshot(_ path: String, _ historyDir: String?) {
    let result = DiskScanner().scan(ScanOptions(rootPath: path))
    let store = historyDir.map { SnapshotStore(directory: URL(fileURLWithPath: $0)) }
        ?? SnapshotStore()
    let digest = DiskDigest.of(store: result.store, stats: result.stats)
    do {
        let url = try store.write(digest)
        let size = (try? Data(contentsOf: url).count) ?? 0
        print("wrote \(digest.folders.count) folders, \(fmt(Int64(size))) -> \(url.path)")
        print("kept snapshots: \(store.list().count)")
    } catch {
        print("could not write: \(error.localizedDescription)")
        exit(1)
    }
}

/// Compares the newest recorded snapshot against the tree as it is now.
func cmdChanges(_ path: String, _ historyDir: String?) {
    let store = historyDir.map { SnapshotStore(directory: URL(fileURLWithPath: $0)) }
        ?? SnapshotStore()
    guard let previous = store.list().last else {
        print("no earlier snapshot; run `dmbench snapshot \(path)` first")
        exit(1)
    }
    let result = DiskScanner().scan(ScanOptions(rootPath: path))
    let now = DiskDigest.of(store: result.store, stats: result.stats)
    guard let old = try? store.read(previous.url) else { print("unreadable snapshot"); exit(1) }

    let diff = DiskDigest.diff(from: old, to: now)
    print("changes since \(old.takenAt)")
    print("  whole tree         \(diff.totalDelta >= 0 ? "+" : "-")\(fmt(abs(diff.totalDelta)))")
    print("  folders moved      \(diff.changes.count)")
    for change in diff.changes.prefix(20) {
        let sign = change.ownDelta >= 0 ? "+" : "-"
        print("  \("\(sign)\(fmt(abs(change.ownDelta)))".leftPadded(11))"
              + "  \(change.kind.rawValue.rightPadded(9))  \(change.path)")
    }
}


final class Peak: @unchecked Sendable {
    private let baseline: Int64
    private var running = false
    private(set) var highWater: Int64 = 0
    init(baseline: Int64) { self.baseline = baseline }
    func start() {
        running = true
        Thread.detachNewThread { [self] in
            while running {
                highWater = max(highWater, Telemetry.footprintBytes() - baseline)
                usleep(300)
            }
        }
    }
    func stop() { running = false; usleep(2000) }
}

/// What one live update costs.
///
/// A relist scans every directory that has just appeared. The overwhelming
/// majority of those hold nothing yet, so the whole cost is setup: sizing the
/// arrays and starting the threads. `statfs` reports the volume's inode count
/// for any path on it, so sizing from that reserved room for the entire disk to
/// measure an empty folder — which is what this command exists to keep honest.
func cmdRelistCost(_ entries: Int, _ runs: Int) {
    let fm = FileManager.default
    let base = fm.currentDirectoryPath + "/tmp/relistcost"
    try? fm.removeItem(atPath: base)
    try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: base) }
    for i in 0..<entries {
        fm.createFile(atPath: base + "/f\(i)", contents: Data(count: 64))
    }

    var fs = statfs()
    _ = statfs(base, &fs)
    let inodes = max(0, Int(fs.f_files) - Int(fs.f_ffree))
    print("directory with \(entries) entries, volume using \(inodes.formatted()) inodes")

    func measure(_ label: String, _ make: () -> ScanOptions) {
        _ = DiskScanner().scan(make())
        let before = Telemetry.footprintBytes()
        // The allocation is transient: it is mapped and thrown away inside one
        // scan, so a reading taken afterwards shows nothing. Sampling from
        // another thread is the only way to see what the process actually held.
        let peak = Peak(baseline: before)
        peak.start()
        let t0 = DispatchTime.now()
        var nodes = 0
        for _ in 0..<runs { nodes = DiskScanner().scan(make()).store.count }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        peak.stop()
        print(String(format: "  %-24@  %8.3f ms   %d nodes   peak footprint +%@",
                     label as NSString, ms / Double(runs), nodes,
                     fmt(peak.highWater) as NSString))
    }
    measure("sized from the volume") { ScanOptions(rootPath: base) }
    measure("sized by the caller") {
        var o = ScanOptions(rootPath: base)
        o.expectedNodes = 4096
        o.threadCount = 2
        return o
    }
}



/// Which directories the filesystem is actually changing, and how big they are.
///
/// A live update costs what the churning directories cost, and a directory with
/// a hundred thousand entries costs a hundred thousand times what an empty one
/// does. Watches without maintaining a tree, so the measurement does not pay
/// the cost it is measuring.
func cmdChurn(_ path: String, _ seconds: Int) {
    print("scanning \(path) for entry counts ...")
    let store = DiskScanner().scan(ScanOptions(rootPath: path)).store

    let tally = Tally()
    let watcher = FileSystemWatcher(paths: [path]) { paths in
        for p in paths {
            var isDir: ObjCBool = false
            let dir = FileManager.default.fileExists(atPath: p.display, isDirectory: &isDir) && isDir.boolValue
                ? p.display : (p.display as NSString).deletingLastPathComponent
            tally.bump(dir)
        }
    }
    print("  watching for \(seconds)s\n")
    watcher.start()
    let deadline = Date().addingTimeInterval(TimeInterval(seconds))
    while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
    watcher.stop()

    let counts = tally.snapshot()
    let total = counts.values.reduce(0, +)
    print("  \(total) events across \(counts.count) directories\n")
    print("  events   entries  directory")
    var chargedEntries = 0
    for (dir, n) in counts.sorted(by: { $0.value > $1.value }) {
        let entries = store.find(path: dir).map { store.children($0).count } ?? -1
        if entries > 0 { chargedEntries += n * entries }
        guard n > 2 else { continue }
        let shown = dir.hasPrefix(path) ? "~" + dir.dropFirst(path.count) : dir
        print(String(format: "  %6d  %8@  %@", n,
                     (entries < 0 ? "?" : entries.formatted()) as NSString,
                     String(shown.prefix(88)) as NSString))
    }
    print("\n  rows a relist would append if every event were applied "
          + "separately: \(chargedEntries.formatted())")
}


/// What the live tree pays when hard links move, on a tree of real size.
///
/// A batch that touches a file with more than one link is settled at flush
/// end by a pass over the whole inode column. This times three batches on
/// the same tree: one touching an ordinary file (the baseline), one making a
/// single hard link, and one making `links` of them at once — what a
/// package manager does to a node_modules. The difference from the baseline
/// is the settling pass. Writes only inside a folder it makes and removes.
func cmdLinkCost(_ path: String, _ links: Int) {
    let fm = FileManager.default
    let lab = URL(fileURLWithPath: path).appendingPathComponent(".dmbench-linkcost-\(getpid())")
    try? fm.createDirectory(at: lab, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: lab) }
    // The sources in a folder of their own, and every run's links in empty
    // folders made before the scan: each timed flush then relists one small
    // known folder, and what grows with the tree is the hard-link pass alone.
    let sources = lab.appendingPathComponent("src")
    try? fm.createDirectory(at: sources, withIntermediateDirectories: true)
    for i in 0..<links { try? Data(count: 100).write(to: sources.appendingPathComponent("\(i)")) }
    // A file of its own among the sources: resizing it relists a folder whose
    // every other entry is a link the tree has already settled.
    try? Data(count: 100).write(to: sources.appendingPathComponent("resized"))
    try? Data(count: 100).write(to: lab.appendingPathComponent("plain"))
    let runs = 3
    for run in 0..<runs {
        for kind in ["one", "many"] {
            try? fm.createDirectory(at: lab.appendingPathComponent("\(kind)-\(run)"), withIntermediateDirectories: true)
        }
    }

    print("scanning \(path) ...")
    let started = Date()
    let tree = LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: path)))
    let nodes = tree.withStore { $0.count }
    print(String(format: "  %@ nodes in %.1f s\n", nodes.formatted() as NSString,
                 Date().timeIntervalSince(started)))

    // What the window feels: a reader taking the tree lock over and over, as
    // drawing does, and the longest it had to wait while the flush ran.
    final class Reader: @unchecked Sendable {
        let lock = NSLock()
        var running = true, longest = 0.0
    }
    func timed(_ label: String, _ events: [URL]) {
        let reader = Reader()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while true {
                reader.lock.lock(); let go = reader.running; reader.lock.unlock()
                guard go else { break }
                let t = DispatchTime.now().uptimeNanoseconds
                _ = tree.withStore { $0.count }
                let waited = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
                reader.lock.lock(); reader.longest = max(reader.longest, waited); reader.lock.unlock()
                usleep(200)
            }
            done.signal()
        }
        let t = Date()
        tree.flushNow(events: events.map { RawPath($0.path) })
        let took = Date().timeIntervalSince(t) * 1000
        reader.lock.lock(); reader.running = false; reader.lock.unlock()
        done.wait()
        print("  " + label.padding(toLength: 34, withPad: " ", startingAt: 0)
              + String(format: "%8.1f ms   longest wait for the tree %7.2f ms", took, reader.longest))
    }
    for run in 0..<runs {
        print("run \(run + 1)")
        try? Data(count: 200 + run).write(to: lab.appendingPathComponent("plain"))
        timed("ordinary file resized", [lab.appendingPathComponent("plain")])
        let one = lab.appendingPathComponent("one-\(run)/link")
        try? fm.linkItem(at: sources.appendingPathComponent("0"), to: one)
        timed("one hard link made", [one])
        var made: [URL] = []
        for i in 0..<links {
            let l = lab.appendingPathComponent("many-\(run)/\(i)")
            try? fm.linkItem(at: sources.appendingPathComponent("\(i)"), to: l)
            made.append(l)
        }
        timed("\(links) hard links made at once", made)
        try? Data(count: 300 + run).write(to: sources.appendingPathComponent("resized"))
        timed("a file resized beside \(links) links", [sources.appendingPathComponent("resized")])
    }
}

/// What a search costs while somebody is typing.
func cmdFind(_ path: String, _ needle: String) {
    let store = DiskScanner().scan(ScanOptions(rootPath: path)).store
    print("\(store.count.formatted()) nodes")
    for probe in [needle, needle.lowercased(), "/" + needle] {
        let t0 = DispatchTime.now()
        let found = Find.search(store: store, needle: probe, limit: 300)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        print(String(format: "  %-28@ %7.1f ms  %d shown of %d", probe as NSString, ms,
                     found.items.count, found.total))
    }
    for item in Find.search(store: store, needle: needle, limit: 5).items {
        print("    \(fmt(item.physical))  \(item.kind)  \(item.path)")
    }
}

/// What a content question costs against the real index, and how much of the
/// answer is inside the tree that was scanned.
///
/// The claim the content filter rests on: asking the index once scales with the
/// number of matches, while asking per file scales with the size of the tree.
/// This is where that is checked on a real machine rather than assumed.
func cmdContent(_ path: String) {
    let store = DiskScanner().scan(ScanOptions(rootPath: path)).store
    print("\(store.count.formatted()) nodes under \(path)")
    for question in ContentQuestion.allCases {
        guard let predicate = question.predicate() else { continue }
        let t0 = DispatchTime.now()
        let paths = SpotlightQuery.paths(matching: predicate, under: [path])
        let queryMs = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6

        let t1 = DispatchTime.now()
        var filter = FileFilter()
        filter.content = ContentMatches(paths: paths, token: question.rawValue)
        let page = FileTable.page(store: store, filter: filter, sort: .size, limit: 5)
        let joinMs = Double(DispatchTime.now().uptimeNanoseconds - t1.uptimeNanoseconds) / 1e6

        let label = question.rawValue.padding(toLength: 20, withPad: " ", startingAt: 0)
        print(String(format: "  %@ %7.0f ms query, %6.0f ms join → %d indexed, %d in the tree, %@",
                     label, queryMs, joinMs, paths.count, page.total,
                     fmt(page.totalPhysical)))
        for row in page.rows.prefix(3) { print("      \(fmt(row.physical))  \(row.path)") }
    }
}

/// One line per sort key, every field starting at the same column.
private func report(_ label: String, _ ms: Double, _ page: FileTablePage) {
    let name = label.padding(toLength: 11, withPad: " ", startingAt: 0)
    let rows = "\(page.rows.count) of \(page.total.formatted())"
    print(String(format: "  %@%7.1f ms   %@", name, ms,
                 rows.padding(toLength: 20, withPad: " ", startingAt: 0) + fmt(page.totalPhysical)))
}

/// What the flat table costs, per sort key.
///
/// The claim the screen rests on is that re-ordering ten million files does
/// not mean sorting ten million files: the walk keeps only the page it is
/// about to show. This is where that claim is checked against a real tree
/// rather than a fixture.
func cmdTable(_ path: String, _ limit: Int) {
    let store = DiskScanner().scan(ScanOptions(rootPath: path)).store
    print("\(store.count.formatted()) nodes, page of \(limit)")
    // The table's own total, summed file by file, against what the scan
    // aggregated bottom-up. They are two routes to the same number, and a
    // footer that disagrees with the map is worse than no footer.
    print("  tree total \(fmt(store.totalPhysical[0]))")
    for sort in FileSort.allCases {
        var best = Double.infinity
        var page = FileTablePage()
        for _ in 0..<3 {
            let t0 = DispatchTime.now()
            page = FileTable.page(store: store, sort: sort, ascending: false, limit: limit)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
        }
        report(sort.rawValue, best, page)
    }
    // A filtered pass costs the same walk plus the test, and it is the shape
    // most likely to be run repeatedly while somebody narrows an answer.
    var filter = FileFilter()
    filter.categories = [.video]
    filter.minBytes = 100 << 20
    let t0 = DispatchTime.now()
    let filtered = FileTable.page(store: store, filter: filter, sort: .size, limit: limit)
    let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
    report("video>100M", ms, filtered)
    for row in filtered.rows.prefix(5) { print("    \(fmt(row.physical))  \(row.path)") }
}

final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func bump(_ key: String) { lock.lock(); counts[key, default: 0] += 1; lock.unlock() }
    func snapshot() -> [String: Int] { lock.lock(); defer { lock.unlock() }; return counts }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// What the live tree costs while it is just sitting there.
///
/// The question a battery complaint actually asks is what share of wall clock
/// the app spends working when nobody has touched it. Scans the tree, watches
/// it for a while, and reports the duty cycle and how far the store drifted.
///
/// `--churn` makes the changes itself, at a steady rate, in a fixture made by
/// `dmbench fixture` and nowhere else: a new file in a random folder every
/// ten milliseconds, and the oldest such file removed once a folder holds
/// more than five. Every one rebuilds that folder's child block, which is
/// the growth compaction exists for. `--compact[=floor]` compacts whenever
/// the tree says it is due, as the app does, with the floor given (the
/// standard million is out of reach for a fixture).
func cmdLive(_ path: String, _ seconds: Int, churn: Bool, compactFloor: Int?) {
    if churn, !FileManager.default.fileExists(atPath: path + "/" + fixtureMarker) {
        print("refusing to churn \(path): not a fixture made by `dmbench fixture`")
        return
    }
    print("scanning \(path) ...")
    let result = DiskScanner().scan(ScanOptions(rootPath: path))
    let tree = LiveTree(result: result)
    let startNodes = result.store.count
    let baseline = Telemetry.footprintBytes()
    print("  \(startNodes.formatted()) nodes; watching for \(seconds)s"
          + (churn ? ", churning" : "")
          + (compactFloor.map { ", compacting past \($0.formatted()) dead rows" } ?? "") + "\n")

    let ticks = Counter()
    tree.onChange = { ticks.bump() }
    let compactions = CompactionLog()
    if let floor = compactFloor {
        tree.compactionPolicy = .init(floor: floor, ratio: LiveTree.CompactionPolicy.standard.ratio)
        tree.onCompactionDue = { [weak tree] in
            guard let tree, compactions.begin() else { return }
            // Off the apply queue, which is the one asking.
            DispatchQueue.global(qos: .utility).async {
                defer { compactions.end() }
                let ready = DispatchSemaphore(value: 0)
                let box = PreparedBox()
                tree.prepareCompaction { box.value = $0; ready.signal() }
                ready.wait()
                guard let prepared = box.value else { return }
                let t0 = DispatchTime.now().uptimeNanoseconds
                while true {
                    switch tree.tryCommit(prepared) {
                    case .committed:
                        let commit = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
                        compactions.add(prepareMs: prepared.prepareSeconds * 1000, commitMs: commit,
                                        before: prepared.rowsBefore, after: prepared.rowsAfter)
                        return
                    case .stale: return
                    case .busy: usleep(1000)
                    }
                }
            }
        }
    }
    tree.startWatching()
    let churner = churn ? FixtureChurner(root: path) : nil
    churner?.start()

    var cpuBefore = rusage()
    getrusage(RUSAGE_SELF, &cpuBefore)
    let t0 = Date()
    let deadline = t0.addingTimeInterval(TimeInterval(seconds))
    var peakNodes = startNodes
    var peakFootprint = Telemetry.footprintBytes() - baseline
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        peakNodes = max(peakNodes, tree.withStore { $0.count })
        peakFootprint = max(peakFootprint, Telemetry.footprintBytes() - baseline)
    }
    churner?.stop()
    var cpuAfter = rusage()
    getrusage(RUSAGE_SELF, &cpuAfter)
    tree.stopWatching()

    func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    let cpu = (secs(cpuAfter.ru_utime) - secs(cpuBefore.ru_utime))
            + (secs(cpuAfter.ru_stime) - secs(cpuBefore.ru_stime))
    let wall = Date().timeIntervalSince(t0)
    let endNodes = tree.withStore { $0.count }
    print(String(format: "  CPU %.1fs over %.0fs wall = %.1f%% of one core",
                 cpu, wall, cpu / wall * 100))
    print("  \(tree.changeCount) tree changes, \(ticks.value) UI notifications"
          + (churner.map { ", \($0.events) changes made" } ?? ""))
    print("  store \(startNodes.formatted()) -> \(endNodes.formatted()) nodes "
          + "(+\(fmt(Int64(endNodes - startNodes) * 39)) of rows), peak \(peakNodes.formatted()), "
          + "\(tree.deadNodes.formatted()) dead at the end")
    print("  footprint +\(fmt(Telemetry.footprintBytes() - baseline)) at the end, "
          + "peak +\(fmt(peakFootprint)) over the scanned tree")
    if compactFloor != nil { compactions.printSummary() }
    print(String(format: "  next debounce would be %.2fs", tree.flushDelay))
}

/// Every compaction `dmbench live --compact` made, for the summary.
final class CompactionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var rows: [(prepareMs: Double, commitMs: Double, before: Int, after: Int)] = []

    func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if running { return false }
        running = true
        return true
    }

    func end() { lock.lock(); running = false; lock.unlock() }

    func add(prepareMs: Double, commitMs: Double, before: Int, after: Int) {
        lock.lock(); rows.append((prepareMs, commitMs, before, after)); lock.unlock()
    }

    func printSummary() {
        lock.lock(); let all = rows; lock.unlock()
        print("  \(all.count) compactions")
        guard !all.isEmpty else { return }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        print(String(format: "  prepare median %.1f ms (max %.1f), commit median %.2f ms (max %.2f)",
                     median(all.map(\.prepareMs)), all.map(\.prepareMs).max()!,
                     median(all.map(\.commitMs)), all.map(\.commitMs).max()!))
        let shown = all.prefix(6).map { "\($0.before.formatted())->\($0.after.formatted())" }
        print("  rows per compaction: \(shown.joined(separator: ", "))" + (all.count > 6 ? ", ..." : ""))
    }
}

final class PreparedBox: @unchecked Sendable { var value: LiveTree.PreparedCompaction? }

/// The file `dmbench fixture` leaves behind, and the only thing `--churn`
/// will write next to.
let fixtureMarker = ".dmbench-fixture"

/// A folder of folders of small files, made fresh, for `live --churn`.
func cmdFixture(_ path: String, folders: Int, files: Int) {
    let fm = FileManager.default
    if let existing = try? fm.contentsOfDirectory(atPath: path), !existing.isEmpty {
        print("refusing: \(path) exists and is not empty")
        return
    }
    do {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        let bytes = Data(count: 100)
        for f in 0..<folders {
            let dir = path + "/d\(f)"
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: false)
            for i in 0..<files { try bytes.write(to: URL(fileURLWithPath: dir + "/f\(i)")) }
        }
        try Data().write(to: URL(fileURLWithPath: path + "/" + fixtureMarker))
        print("made \(folders) folders of \(files) files in \(path)")
    } catch {
        print("failed: \(error)")
    }
}

/// Changes a fixture at a steady rate, from its own thread, with a fixed
/// seed so two runs make the same changes.
final class FixtureChurner: @unchecked Sendable {
    private let folders: [String]
    private let lock = NSLock()
    private var stopped = false
    private var made = 0

    init(root: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        folders = names.filter { $0.hasPrefix("d") }.sorted().map { root + "/" + $0 }
    }

    var events: Int { lock.lock(); defer { lock.unlock() }; return made }

    func start() { Thread { [self] in run() }.start() }

    func stop() { lock.lock(); stopped = true; lock.unlock() }

    private func run() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var extras: [String: [String]] = [:]
        var seq = 0
        let bytes = Data(count: 100)
        while true {
            lock.lock(); let done = stopped; lock.unlock()
            if done || folders.isEmpty { return }
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let dir = folders[Int(state >> 33) % folders.count]
            seq += 1
            let file = dir + "/c\(seq)"
            try? bytes.write(to: URL(fileURLWithPath: file))
            extras[dir, default: []].append(file)
            if extras[dir]!.count > 5 { try? FileManager.default.removeItem(atPath: extras[dir]!.removeFirst()) }
            lock.lock(); made += 1; lock.unlock()
            usleep(10_000)
        }
    }
}

/// Times a folder comparison, and separates the two halves of the cost:
/// walking both sides, and everything the comparison itself does on top.
///
/// The second half is the one that moves when the merge changes. It opens every
/// folder to collect the decisions, so a change to how names are paired shows
/// up here and nowhere else.
func cmdCompare(_ left: String, _ right: String, verify: Bool = false) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let scanned = DiskScanner().scan(ScanOptions(rootPath: left))
    let scanOnly = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9

    let t1 = DispatchTime.now().uptimeNanoseconds
    guard case .success(let c) = FolderDiff.compare(left: left, right: right) else {
        print("refused"); return
    }
    let whole = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e9

    print("compare \(left) against \(right)")
    print("  items              \(c.leftItems) / \(c.rightItems)")
    print("  decisions          \(c.entries.count)")
    print("  identical          \(c.summary.identical)")
    print("  differs            \(c.summary.differing)")
    print("  only one side      \(c.summary.onlyLeft) / \(c.summary.onlyRight)")
    print("  ignored names      \(c.summary.ignored)")
    print("  unreadable         \(c.unreadable)")
    print("  one side scanned   \(String(format: "%.2fs", scanOnly))"
          + "  (\(scanned.stats.files + scanned.stats.directories) nodes)")
    print("  whole comparison   \(String(format: "%.2fs", whole))")
    print("  over two scans     \(String(format: "%.2fs", max(0, whole - scanOnly * 2)))")

    let t2 = DispatchTime.now().uptimeNanoseconds
    var rows = 0
    var stack: [Int32] = [0]
    while let id = stack.popLast() {
        for child in c.tree.children(of: id) {
            rows += 1
            if c.tree.isOpen(child) || c.tree.kind(child) == .differs { stack.append(child) }
        }
    }
    print("  walking every row  \(String(format: "%.2fs", Double(DispatchTime.now().uptimeNanoseconds - t2) / 1e9))"
          + "  (\(rows) rows)")

    guard verify else { return }
    // The claim the space-freeing directions stand on, against real bytes.
    let t3 = DispatchTime.now().uptimeNanoseconds
    var lastReport: Int64 = 0
    let check = FolderDiff.verify(c, progressStep: 1 << 30) { read in
        if read - lastReport >= 1 << 30 { lastReport = read; print("    read \(fmt(read)) ...") }
    }
    let took = Double(DispatchTime.now().uptimeNanoseconds - t3) / 1e9
    print("\ncontent check")
    print("  pairs read         \(check.pairsChecked)")
    print("  bytes read         \(fmt(check.bytesRead))")
    print("  differing          \(check.differing.count)")
    print("  unreadable         \(check.unreadable.count)")
    print("  left in iCloud     \(check.notDownloaded.count)")
    print("  agreed             \(check.agreed)")
    print("  took               \(String(format: "%.1fs", took))"
          + (took > 0 ? "  (\(fmt(Int64(Double(check.bytesRead) / took)))/s)" : ""))
    for path in check.differing.prefix(5) { print("    differs: \(path)") }
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "volume" {
case "volume": cmdVolume()
case "validate": cmdValidate(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path)
case "scan": cmdScan(args.count > 2 ? Array(args.dropFirst(2)) : [FileManager.default.homeDirectoryForCurrentUser.path])
case "dupes": cmdDupes(args.count > 2 ? Array(args.dropFirst(2)) : [FileManager.default.homeDirectoryForCurrentUser.path])
case "snapshot": cmdSnapshot(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                             args.count > 3 ? args[3] : nil)
case "changes": cmdChanges(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                           args.count > 3 ? args[3] : nil)
case "cleanup": cmdCleanup(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path)
case "content": cmdContent(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path)
case "table": cmdTable(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                       args.count > 3 ? (Int(args[3]) ?? 1000) : 1000)
case "find": cmdFind(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                     args.count > 3 ? args[3] : "node_modules")
case "churn": cmdChurn(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                       args.count > 3 ? (Int(args[3]) ?? 120) : 120)
case "live":
    let flags = args.dropFirst(2).filter { $0.hasPrefix("--") }
    let rest = args.dropFirst(2).filter { !$0.hasPrefix("--") }
    let compact = flags.first { $0.hasPrefix("--compact") }.map {
        $0.split(separator: "=").dropFirst().first.flatMap { Int($0) } ?? LiveTree.CompactionPolicy.standard.floor
    }
    cmdLive(rest.first ?? FileManager.default.homeDirectoryForCurrentUser.path,
            rest.dropFirst().first.flatMap { Int($0) } ?? 120,
            churn: flags.contains("--churn"), compactFloor: compact)
case "fixture": cmdFixture(args.count > 2 ? args[2] : "tmp/fixture",
                           folders: args.count > 3 ? (Int(args[3]) ?? 200) : 200,
                           files: args.count > 4 ? (Int(args[4]) ?? 500) : 500)
case "linkcost": cmdLinkCost(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                             args.count > 3 ? (Int(args[3]) ?? 2000) : 2000)
case "relistcost": cmdRelistCost(args.count > 2 ? (Int(args[2]) ?? 8) : 8,
                                 args.count > 3 ? (Int(args[3]) ?? 40) : 40)
case "metrics": cmdMetrics(args.count > 2 ? (Int(args[2]) ?? 10) : 10)
case "compare": cmdCompare(args.count > 3 ? args[2] : ".", args.count > 3 ? args[3] : ".",
                           verify: args.contains("--verify"))
case "comparereuse": cmdCompareReuse(args.count > 3 ? args[2] : ".", args.count > 3 ? args[3] : ".")
case "verify": cmdVerify(Array(args.dropFirst(2)))
case "verifytop": cmdVerifyTop(args.count > 2 ? args[2] : FileManager.default.homeDirectoryForCurrentUser.path,
                               budget: args.count > 3 ? (Int64(args[3]) ?? 0) << 30 : 12 << 30)
default: print("usage: dmbench [volume | validate <path> | scan <path> [path...]"
               + " | dupes <path> | compare <left> <right> [--verify]"
               + " | verify <path> <path> | verifytop <path> [GB]"
               + " | cleanup <path> | snapshot <path> [dir] | changes <path> [dir]"
               + " | table <path> [rows] | content <path> | find <path> <needle> | churn <path> [seconds] | live <path> [seconds] [--churn] [--compact[=floor]] | fixture <dir> [folders] [files] | relistcost [entries] [runs] | linkcost <path> [links] | metrics [n]]")
}
