import DiskMapCore
import Foundation

/// The plain-text report a user reads in full before anything leaves the Mac.
///
/// Built from facts the app already holds: the bundle, the system, the last
/// scan's counts, the metrics file (which by design holds no path or name) and
/// the last crash. Never from the scanned tree itself, so no file or folder
/// name can reach it from there. The text is English whatever the app's
/// language, because the reader at the other end is the maintainer.
///
/// Nothing here sends anything. A report leaves only when the user hands it to
/// the browser, to Mail, to a file or to the clipboard.
struct ProblemReport {
    struct System: Equatable {
        var appVersion: String
        var build: String
        var macOS: String
        var model: String
        var chip: String
        var memoryBytes: UInt64
        var architecture: String
        var language: String
        var fullDiskAccess: Bool
    }

    /// The scan in the window the report was opened from.
    struct Scan {
        var roots: Int
        var stats: ScanStats
    }

    var system: System
    var scan: Scan?
    /// Records from `metrics.jsonl`, oldest first.
    var history: [Telemetry.Record] = []
    var crash: CrashWatch.Crash?
    /// What the user typed: what happened, and the steps.
    var description: String = ""
    var generated: Date = Date()
    /// Rewritten to "~" wherever it appears.
    var home: String = NSHomeDirectory()

    static let repository = "https://github.com/mmdemirbas/diskmap"
    static let ideaURL = URL(string: repository + "/issues/new?template=idea.yml")!
    static let discussionsURL = URL(string: repository + "/discussions")!
    /// GitHub refuses longer issue links; the limit is approximate, so this
    /// stays under it.
    static let urlLimit = 7_500

    // MARK: - The text

    /// Everything, as the user reads it and as it is saved, copied or mailed.
    var text: String {
        var out = "Disk Map problem report\n"
        out += "Generated: \(Self.utc(generated))\n\n"
        out += "What happened\n-------------\n"
        let typed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        out += (typed.isEmpty ? "(not filled in)" : typed) + "\n\n"
        out += diagnosticsBody
        return redact(out)
    }

    /// The part a maintainer reads: everything but what the user typed.
    var diagnostics: String { redact(diagnosticsBody) }

    private var diagnosticsBody: String {
        var out = ""
        section(&out, "App", [
            "Version: \(system.appVersion) (build \(system.build))",
            "Language: \(system.language)",
            "Full Disk Access: \(system.fullDiskAccess ? "granted" : "not granted")",
        ])
        section(&out, "Mac", [
            "macOS: \(system.macOS)",
            "Model: \(system.model)",
            "Chip: \(system.chip) (\(system.architecture))",
            "Memory: \(Self.memory(system.memoryBytes))",
        ])
        if let scan {
            let s = scan.stats
            section(&out, "Last scan in this window", [
                "Places scanned: \(scan.roots)",
                "Files: \(s.files), folders: \(s.directories), symbolic links: \(s.symlinks)",
                "On disk: \(Self.bytes(s.totalPhysical)), apparent size: \(Self.bytes(s.totalLogical))",
                "Duration: \(Self.seconds(s.elapsed))",
                "Stopped early: \(s.cancelled ? "yes" : "no")",
                "Unreadable folders: \(s.unreadableDirectories)",
                "Folders not scanned (stopped early): \(s.unscannedDirectories)",
                "Mount points skipped: \(s.skippedMountPoints)",
                "Cloned files: \(s.clonedFiles), sharing \(Self.bytes(s.cloneSharedBytes))",
                "Extra hard links: \(s.hardlinkDuplicates), \(Self.bytes(s.hardlinkDuplicateLogical))",
                "iCloud placeholders: \(s.datalessCount), compressed files: \(s.compressedCount)",
            ])
        } else {
            section(&out, "Last scan in this window", ["No scan in this window."])
        }
        section(&out, "Recent scans (metrics.jsonl)", recentScans)
        section(&out, "Slowest stages (metrics.jsonl)", slowStages)
        section(&out, "Recent problems (metrics.jsonl)", recentProblems)
        if let crash {
            var lines = ["Noticed: \(Self.utc(crash.noticed))"]
            lines += crash.details
            section(&out, "Last crash", lines)
        } else {
            section(&out, "Last crash", ["None recorded."])
        }
        return out
    }

    private func section(_ out: inout String, _ title: String, _ lines: [String]) {
        out += title + "\n" + String(repeating: "-", count: title.count) + "\n"
        out += (lines.isEmpty ? ["None recorded."] : lines).joined(separator: "\n") + "\n\n"
    }

    // MARK: - From the metrics file

    /// Full scans only: a record with places to scan.
    private var recentScans: [String] {
        history.filter { $0.event == "scan" && Int($0.fields["roots"] ?? "0") ?? 0 > 0 }
            .suffix(5).map { r in
                let f = r.fields
                return "\(r.time)  files \(f["files"] ?? "?"), folders \(f["dirs"] ?? "?"), "
                    + "\(Self.seconds((r.ms ?? 0) / 1000)), unreadable \(f["unreadable"] ?? "?"), "
                    + "hard links \(f["hardlinks"] ?? "?"), memory \(Self.bytes(Int64(f["footprint"] ?? "") ?? 0))"
            }
    }

    /// Per stage, over the last few thousand records: how often, the median,
    /// and the worst. The six with the worst worst-case.
    private var slowStages: [String] {
        var byStage: [String: [Double]] = [:]
        for r in history.suffix(5_000) { if let ms = r.ms { byStage[r.event, default: []].append(ms) } }
        return byStage.map { ($0.key, $0.value.sorted()) }
            .sorted { $0.1.last! > $1.1.last! }
            .prefix(6)
            .map { stage, times in
                "\(stage): \(times.count) runs, median \(Self.seconds(times[times.count / 2] / 1000)), "
                    + "worst \(Self.seconds(times.last! / 1000))"
            }
    }

    private var recentProblems: [String] {
        history.filter { $0.event.hasPrefix("problem.") }.suffix(10).map { r in
            var line = "\(r.time)  \(r.event.dropFirst("problem.".count))"
            if let reason = r.fields["reason"] { line += ": " + Self.scrub(reason) }
            if let count = r.fields["count"] { line += " (\(count))" }
            return line
        }
    }

    // MARK: - Privacy

    /// The home folder becomes "~", and any other home folder loses its owner's
    /// name. Run over the whole text, what the user typed included.
    func redact(_ text: String) -> String {
        Self.redact(text, home: home)
    }

    static func redact(_ text: String, home: String) -> String {
        var out = text
        let trimmed = home.hasSuffix("/") ? String(home.dropLast()) : home
        if trimmed.count > 1 {
            // Only the whole folder name: "/Users/ann" is not inside "/Users/anna".
            let pattern = "(/private)?" + NSRegularExpression.escapedPattern(for: trimmed)
                + #"(?=$|[/\s"'“”(),;:])"#
            out = out.replacingOccurrences(of: pattern, with: "~", options: .regularExpression)
        }
        return out.replacingOccurrences(of: #"/Users/[^/\s"'“”]+"#, with: "/Users/<user>",
                                        options: .regularExpression)
    }

    /// A problem's reason is an error description, and an error description can
    /// quote the file it was about. Quoted text and anything shaped like a path
    /// are taken out.
    static func scrub(_ reason: String) -> String {
        reason
            .replacingOccurrences(of: #"“[^”]*”|"[^"]*"|‘[^’]*’"#, with: "“…”", options: .regularExpression)
            .replacingOccurrences(of: #"(file://)?(~/|(?<![\w.])/)[^\s,;:“”"']+"#, with: "<path>",
                                  options: .regularExpression)
    }

    // MARK: - Leaving the app

    /// A prefilled GitHub issue, and what has to go on the clipboard because it
    /// did not fit in the link. Three tries, each smaller: everything; the
    /// diagnostics on the clipboard; the whole report on the clipboard.
    func githubIssue(limit: Int = ProblemReport.urlLimit) -> (url: URL, clipboard: String?) {
        let typed = redact(description.trimmingCharacters(in: .whitespacesAndNewlines))
        let firstLine = typed.split(separator: "\n").first.map(String.init) ?? ""
        let title = firstLine.count > 80 ? String(firstLine.prefix(79)) + "…" : firstLine
        let version = "\(system.appVersion) (build \(system.build))"
        let environment = "macOS \(system.macOS), \(system.model), \(system.chip), "
            + Self.memory(system.memoryBytes)

        func url(what: String, logs: String) -> URL {
            Self.issueURL(["template": "bug.yml", "title": title, "what": what,
                           "version": version, "environment": environment, "logs": logs])
        }
        let full = url(what: typed, logs: diagnostics)
        if full.absoluteString.count <= limit { return (full, nil) }
        let pasteHere = "The diagnostics did not fit in the link. Disk Map put them on the clipboard: paste them here."
        let partial = url(what: typed, logs: pasteHere)
        if partial.absoluteString.count <= limit { return (partial, diagnostics) }
        let bare = Self.issueURL(["template": "bug.yml", "title": title, "version": version,
                                  "environment": environment,
                                  "what": "The report did not fit in the link. Disk Map put all of it on the clipboard: paste it here."])
        return (bare, text)
    }

    /// Encoded by hand: `URLComponents` leaves "+" alone, which the server
    /// reads as a space.
    static func issueURL(_ fields: [String: String]) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let query = fields.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
        return URL(string: repository + "/issues/new?" + query)!
    }

    /// The support address, when the build carries one. Empty or missing means
    /// there is no email route, and the button is not shown.
    static func supportEmail(_ info: [String: Any]?) -> String? {
        guard let raw = info?["DMSupportEmail"] as? String else { return nil }
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.contains("@") ? address : nil
    }

    var emailSubject: String { "Disk Map problem report (\(system.appVersion), build \(system.build))" }

    // MARK: - Formats

    /// Memory the way About This Mac states it: binary gigabytes, whole.
    static func memory(_ bytes: UInt64) -> String {
        "\(Int((Double(bytes) / Double(1 << 30)).rounded())) GB"
    }

    static func utc(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// Decimal units, as the Finder counts, with the exact figure beside them.
    static func bytes(_ n: Int64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB", "PB"]
        var value = Double(n)
        var unit = 0
        while value >= 1000, unit < units.count - 1 { value /= 1000; unit += 1 }
        if unit == 0 { return "\(n) bytes" }
        return String(format: "%.1f %@ (%lld bytes)", value, units[unit], n)
    }

    static func seconds(_ s: Double) -> String {
        s < 1 ? String(format: "%.0f ms", s * 1000) : String(format: "%.1f s", s)
    }
}

// MARK: - What the system says about itself

extension ProblemReport.System {
    /// Read from the bundle, `sysctl` and the process. A build run from the
    /// package has no bundle version, and says so.
    static func current(language: String, fullDiskAccess: Bool,
                        info: [String: Any]? = Bundle.main.infoDictionary) -> Self {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let osBuild = sysctl("kern.osversion").map { " (\($0))" } ?? ""
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return Self(appVersion: info?["CFBundleShortVersionString"] as? String ?? "development build",
                    build: info?["CFBundleVersion"] as? String ?? "none",
                    macOS: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)\(osBuild)",
                    model: sysctl("hw.model") ?? "unknown",
                    chip: sysctl("machdep.cpu.brand_string") ?? "unknown",
                    memoryBytes: ProcessInfo.processInfo.physicalMemory,
                    architecture: arch,
                    language: language,
                    fullDiskAccess: fullDiskAccess)
    }

    private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}
