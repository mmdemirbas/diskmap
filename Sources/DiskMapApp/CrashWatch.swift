import DiskMapCore
import Foundation
import MetricKit

/// Notices, on the next launch, that the last run did not end normally, and
/// offers a report about it once.
///
/// Three witnesses, because none of them is complete on its own:
///
/// - **A sentinel file**, holding the start time at launch and a quit mark
///   after a normal quit. A start time at the next launch means the last run
///   ended some other way. It
///   needs nothing from the system and catches every crash, but says nothing
///   about why.
/// - **The crash reports macOS writes** to `~/Library/Logs/DiagnosticReports`,
///   named for the executable. They say why, but arrive a few seconds after the
///   crash, so a quick relaunch can beat them.
/// - **MetricKit**, which delivers a crash diagnostic after the fact. The SDK
///   marks `MXMetricManager` and `MXCrashDiagnostic` available from macOS 12,
///   so it is used where it answers, and nothing depends on it.
///
/// All three can describe the same crash. What was offered is written down, and
/// a witness that turns up later for a crash already offered is attached to it
/// rather than offered again. Nothing here opens a network connection: the
/// files are read where macOS left them, and only the user can send a report.
struct CrashWatch {
    /// One crash, as far as the next report is concerned. Plain English lines
    /// built from what macOS recorded, never from anything a scan saw.
    struct Crash: Codable, Equatable, Sendable {
        var id: String
        /// When the launch that found it ran.
        var noticed: Date
        /// When the run that crashed had started, from the sentinel.
        var runStarted: Date?
        /// The crash report this was matched with, if one was found.
        var reportFile: String?
        var details: [String]
    }

    /// A crash diagnostic from MetricKit, reduced to the lines a report shows.
    struct Diagnostic: Equatable, Sendable {
        var time: Date
        var lines: [String]
    }

    /// What was already offered, so the same crash is never offered twice.
    struct State: Codable, Equatable {
        /// The newest crash report already looked at.
        var lastReportDate: Date
        /// The newest MetricKit diagnostic already looked at.
        var lastDiagnosticDate: Date
        var lastCrash: Crash?
    }

    /// Where the sentinel and the state live: the app's Application Support
    /// folder in the app, a temporary folder in tests.
    let directory: URL
    /// Where macOS writes crash reports.
    let reportsDirectory: URL
    /// The executable's name, which is what macOS names its reports after.
    let executableName: String

    var sentinelURL: URL { directory.appendingPathComponent("running") }
    var stateURL: URL { directory.appendingPathComponent("crash-watch.json") }

    /// The real locations. Only the app calls this; tests name their own.
    static func live() -> CrashWatch {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return CrashWatch(directory: Telemetry.directory,
                          reportsDirectory: home.appendingPathComponent("Library/Logs/DiagnosticReports"),
                          executableName: Bundle.main.executableURL?.lastPathComponent ?? "DiskMap")
    }

    // MARK: - The life of a run

    /// Called once at launch. Returns a crash to offer, or nil when the last
    /// run ended normally or its crash was already offered.
    func launch(now: Date = Date()) -> Crash? {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = loadState()
        // The first launch has nothing to compare with. Reports older than it
        // belong to a build that never offered them, and are left alone.
        var state = existing ?? State(lastReportDate: now, lastDiagnosticDate: now, lastCrash: nil)
        let sentinel = try? String(contentsOf: sentinelURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sentinelFound = sentinel != nil && sentinel != Self.quitMark
        let runStarted = sentinelFound ? sentinel.flatMap(Self.iso.date(from:)) : nil
        defer {
            writeSentinel(now)
            saveState(state)
        }

        let reports = existing == nil ? [] : newReports(after: state.lastReportDate)
        if let newest = reports.map(\.modified).max() {
            state.lastReportDate = max(state.lastReportDate, newest)
        }
        // A report for a crash that happened before the last offer was made is
        // that crash's report, written after the relaunch had already offered
        // it on the sentinel's word alone.
        var fresh: [Report] = []
        for report in reports {
            if var last = state.lastCrash, report.crashTime < last.noticed {
                if last.reportFile == nil {
                    last.reportFile = report.name
                    last.details += report.lines
                    state.lastCrash = last
                }
            } else {
                fresh.append(report)
            }
        }

        guard sentinelFound || !fresh.isEmpty else { return nil }
        let newest = fresh.max { $0.crashTime < $1.crashTime }
        var details: [String] = []
        if sentinelFound {
            let started = runStarted.map { " (it started \(Self.stamp($0)))" } ?? ""
            details.append("The previous run did not quit normally\(started).")
        }
        if let newest {
            details += newest.lines
            if fresh.count > 1 {
                details.append("\(fresh.count) crash reports since the last one offered; this is the newest.")
            }
        } else {
            details.append("macOS had not written a crash report for it yet.")
        }
        let crash = Crash(id: newest?.name ?? "unclean-exit-\(Self.stamp(runStarted ?? now))",
                          noticed: now, runStarted: runStarted, reportFile: newest?.name,
                          details: details)
        state.lastCrash = crash
        return crash
    }

    /// A normal quit. The sentinel is overwritten with a mark rather than
    /// deleted: nothing in the app deletes a file outside the few places a
    /// test allows, and a mark says the same thing.
    func terminate() {
        try? Data(Self.quitMark.utf8).write(to: sentinelURL, options: .atomic)
    }

    static let quitMark = "quit"

    /// MetricKit's diagnostics, whenever they arrive. Returns a crash to offer
    /// only when nothing else had noticed it; otherwise the lines are attached
    /// to the crash already offered.
    func receive(_ diagnostics: [Diagnostic], now: Date = Date()) -> Crash? {
        guard var state = loadState() else { return nil }
        let newer = diagnostics.filter { $0.time > state.lastDiagnosticDate }
            .sorted { $0.time < $1.time }
        guard let newest = newer.last else { return nil }
        state.lastDiagnosticDate = newest.time
        defer { saveState(state) }
        if var last = state.lastCrash, newest.time < last.noticed {
            last.details += newest.lines
            state.lastCrash = last
            return nil
        }
        let crash = Crash(id: "metrickit-\(Self.stamp(newest.time))", noticed: now, runStarted: nil,
                          reportFile: nil, details: newest.lines)
        state.lastCrash = crash
        return crash
    }

    /// The most recent crash, offered or not, for the report to include.
    func lastCrash() -> Crash? { loadState()?.lastCrash }

    // MARK: - Files

    func loadState() -> State? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? Self.decoder.decode(State.self, from: data)
    }

    private func saveState(_ state: State) {
        guard let data = try? Self.encoder.encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }


    private func writeSentinel(_ now: Date) {
        try? Data(Self.iso.string(from: now).utf8).write(to: sentinelURL, options: .atomic)
    }

    /// A crash report macOS wrote for this executable.
    struct Report {
        var name: String
        var modified: Date
        var crashTime: Date
        var lines: [String]
    }

    /// Reports named for this executable and newer than `date`. Only names are
    /// listed until one qualifies; no other app's report is ever opened.
    func newReports(after date: Date) -> [Report] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: reportsDirectory.path) else { return [] }
        var out: [Report] = []
        for name in names where Self.isReport(name, for: executableName) {
            let url = reportsDirectory.appendingPathComponent(name)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  modified > date else { continue }
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let summary = url.pathExtension == "ips" ? Self.summarize(ips: text) : Self.summarize(crash: text)
            out.append(Report(name: name, modified: modified, crashTime: summary.time ?? modified,
                              lines: ["Crash report: \(name)"] + summary.lines))
        }
        return out
    }

    /// `DiskMap-2026-12-01-101010.ips`, or the older `DiskMap_2026-…_host.crash`.
    /// The separator matters: `DiskMapFinder-…` is another executable.
    static func isReport(_ name: String, for executable: String) -> Bool {
        guard name.hasPrefix(executable + "-") || name.hasPrefix(executable + "_") else { return false }
        return name.hasSuffix(".ips") || name.hasSuffix(".crash")
    }

    // MARK: - Reading what macOS wrote

    /// The part of an `.ips` report a maintainer reads first: the exception,
    /// the termination, the runtime's last message, and the top of the thread
    /// that crashed. An `.ips` file is one line of JSON header followed by a
    /// JSON body. Anything missing is skipped rather than fatal.
    static func summarize(ips text: String) -> (time: Date?, lines: [String]) {
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let header = parts.first.flatMap { json(String($0)) } ?? [:]
        let body = parts.count > 1 ? (json(String(parts[1])) ?? [:]) : [:]
        var lines: [String] = []
        let time = (header["timestamp"] as? String).flatMap(ipsTime.date(from:))
        if let stamp = header["timestamp"] as? String { lines.append("Crashed at: \(stamp)") }
        if let version = header["app_version"] as? String {
            let build = (header["build_version"] as? String).map { " (\($0))" } ?? ""
            lines.append("App version: \(version)\(build)")
        }
        if let os = header["os_version"] as? String { lines.append("OS: \(os)") }
        if let exception = body["exception"] as? [String: Any] {
            let parts = ["type", "signal", "codes", "subtype"].compactMap { exception[$0] as? String }
            if !parts.isEmpty { lines.append("Exception: " + parts.joined(separator: ", ")) }
        }
        if let termination = body["termination"] as? [String: Any] {
            let parts = ["namespace", "indicator"].compactMap { termination[$0] as? String }
            if !parts.isEmpty { lines.append("Termination: " + parts.joined(separator: ", ")) }
        }
        if let asi = body["asi"] as? [String: Any] {
            for key in asi.keys.sorted() {
                for message in (asi[key] as? [String]) ?? [] {
                    lines.append("Message (\(key)): \(message)")
                }
            }
        }
        let images = (body["usedImages"] as? [[String: Any]])?.map { $0["name"] as? String ?? "?" } ?? []
        if let threads = body["threads"] as? [[String: Any]] {
            let index = body["faultingThread"] as? Int
                ?? threads.firstIndex { $0["triggered"] as? Bool == true }
            if let index, threads.indices.contains(index) {
                let thread = threads[index]
                let queue = (thread["queue"] as? String).map { ", queue \($0)" } ?? ""
                lines.append("Crashed thread \(index)\(queue):")
                for (n, frame) in ((thread["frames"] as? [[String: Any]]) ?? []).prefix(16).enumerated() {
                    let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0] : nil } ?? "?"
                    let symbol = frame["symbol"] as? String
                        ?? (frame["imageOffset"] as? Int).map { String(format: "0x%x", $0) } ?? "?"
                    let offset = (frame["symbolLocation"] as? Int).map { " + \($0)" } ?? ""
                    lines.append("  \(n)  \(image)  \(symbol)\(offset)")
                }
            }
        }
        return (time, lines)
    }

    /// The older plain-text format: the labelled lines, and the top of the
    /// thread marked as crashed.
    static func summarize(crash text: String) -> (time: Date?, lines: [String]) {
        var lines: [String] = []
        var inCrashed = false
        var frames = 0
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if inCrashed {
                if line.trimmingCharacters(in: .whitespaces).isEmpty || frames >= 16 { inCrashed = false; continue }
                lines.append("  " + line); frames += 1
                continue
            }
            for label in ["Date/Time:", "Version:", "OS Version:", "Exception Type:",
                          "Exception Codes:", "Termination Reason:", "Crashed Thread:"]
            where line.hasPrefix(label) {
                lines.append(line)
            }
            if line.hasPrefix("Thread "), line.contains("Crashed") {
                lines.append(line); inCrashed = true
            }
        }
        return (nil, lines)
    }

    private static func json(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: - Formats

    static func stamp(_ date: Date) -> String { iso.string(from: date) }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// `2026-12-01 10:10:10.00 +0300`, as the `.ips` header writes it.
    private static let ipsTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        return f
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

// MARK: - MetricKit

/// Hands MetricKit's crash diagnostics to the watch. A class because the
/// subscriber protocol is an Objective-C one.
final class CrashDiagnostics: NSObject, MXMetricManagerSubscriber {
    private let deliver: @Sendable ([CrashWatch.Diagnostic]) -> Void

    init(deliver: @escaping @Sendable ([CrashWatch.Diagnostic]) -> Void) {
        self.deliver = deliver
    }

    /// Subscribes, and passes on whatever was already delivered to an earlier
    /// run and is still held.
    func start() {
        let manager = MXMetricManager.shared
        manager.add(self)
        let past = Self.diagnostics(from: manager.pastDiagnosticPayloads)
        if !past.isEmpty { deliver(past) }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let found = Self.diagnostics(from: payloads)
        if !found.isEmpty { deliver(found) }
    }

    static func diagnostics(from payloads: [MXDiagnosticPayload]) -> [CrashWatch.Diagnostic] {
        payloads.flatMap { payload in
            (payload.crashDiagnostics ?? []).map { crash in
                CrashWatch.Diagnostic(time: payload.timeStampBegin, lines: lines(for: crash))
            }
        }
    }

    private static func lines(for crash: MXCrashDiagnostic) -> [String] {
        var lines = ["MetricKit crash diagnostic:"]
        let meta = crash.metaData
        lines.append("  App build: \(crash.applicationVersion) (\(meta.applicationBuildVersion)), OS \(meta.osVersion), \(meta.platformArchitecture)")
        let codes = [("exception type", crash.exceptionType), ("code", crash.exceptionCode), ("signal", crash.signal)]
            .compactMap { name, value in value.map { "\(name) \($0)" } }
        if !codes.isEmpty { lines.append("  " + codes.joined(separator: ", ")) }
        if let reason = crash.terminationReason { lines.append("  Termination: \(reason)") }
        if let reason = crash.exceptionReason {
            lines.append("  Exception: \(reason.className) \(reason.composedMessage)")
        }
        lines += topFrames(crash.callStackTree.jsonRepresentation()).map { "  " + $0 }
        return lines
    }

    /// The first frames of the attributed thread, as binary and offset: what
    /// MetricKit gives without symbols.
    private static func topFrames(_ data: Data) -> [String] {
        guard let tree = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stacks = tree["callStacks"] as? [[String: Any]] else { return [] }
        let stack = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks.first
        var frame = (stack?["callStackRootFrames"] as? [[String: Any]])?.first
        var out: [String] = []
        while let f = frame, out.count < 16 {
            let binary = f["binaryName"] as? String ?? "?"
            let offset = f["offsetIntoBinaryTextSegment"] as? Int ?? 0
            out.append("\(out.count)  \(binary) + \(offset)")
            frame = (f["subFrames"] as? [[String: Any]])?.first
        }
        return out
    }
}
