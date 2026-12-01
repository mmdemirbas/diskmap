import XCTest
import DiskMapCore
@testable import DiskMapApp
@testable import DiskMapScan

/// The report is the one thing the app produces that is meant to leave the
/// Mac, so what it may contain is tested rather than reviewed.
final class ProblemReportTests: XCTestCase {
    private let home = "/Users/ann"

    private let system = ProblemReport.System(
        appVersion: "0.1.0", build: "7", macOS: "15.6.0 (24G84)", model: "Mac14,2",
        chip: "Apple M2", memoryBytes: 16_000_000_000, architecture: "arm64",
        language: "English (en)", fullDiskAccess: false)

    private func record(_ event: String, _ fields: [String: MetricValue]) -> Telemetry.Record {
        Telemetry.testParse(Telemetry.testEncode(event, fields))!
    }

    private func report(_ description: String = "", scan: ProblemReport.Scan? = nil,
                        history: [Telemetry.Record] = [], crash: CrashWatch.Crash? = nil) -> ProblemReport {
        ProblemReport(system: system, scan: scan, history: history, crash: crash,
                      description: description, generated: Date(timeIntervalSince1970: 0), home: home)
    }

    // MARK: - Privacy

    func testHomePathsBecomeTildeAndOtherUsersLoseTheirName() {
        let text = report("It failed on /Users/ann/Documents/tax.pdf and /private/Users/ann/x, "
                          + "also /Users/bob/secret and /Users/anna/keep.").text
        XCTAssertTrue(text.contains("~/Documents/tax.pdf"), text)
        XCTAssertTrue(text.contains("~/x"), text)
        XCTAssertFalse(text.contains("/Users/ann/"), text)
        XCTAssertFalse(text.contains("bob"), text)
        XCTAssertFalse(text.contains("anna"), "another user's name survived: \(text)")
        XCTAssertTrue(text.contains("/Users/<user>/secret"), text)
    }

    func testHomeRedactionReachesTheCrashDetails() {
        let crash = CrashWatch.Crash(id: "x", noticed: Date(timeIntervalSince1970: 0), runStarted: nil,
                                     reportFile: nil,
                                     details: ["Message: Fatal error at /Users/ann/Library/thing"])
        let text = report(crash: crash).text
        XCTAssertTrue(text.contains("~/Library/thing"), text)
        XCTAssertFalse(text.contains(home + "/"), text)
    }

    /// Scans a folder whose names are distinctive and checks that none of them
    /// reaches the report, including the unreadable-folder samples the scan
    /// keeps for the window.
    func testNoNameFromTheScannedTreeReachesTheReport() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("report-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("zebra-folder-quokka")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096)
            .write(to: folder.appendingPathComponent("wombat-secret-file.txt"))
        var stats = DiskScanner().scan(ScanOptions(rootPath: root.path)).stats
        XCTAssertGreaterThan(stats.files, 0)
        stats.unreadableSamples = [folder.path + "/narwhal-unreadable"]

        let text = report(scan: ProblemReport.Scan(roots: 1, stats: stats)).text
        for name in ["zebra", "quokka", "wombat", "narwhal", root.lastPathComponent] {
            XCTAssertFalse(text.contains(name), "\(name) reached the report")
        }
        XCTAssertTrue(text.contains("Files: \(stats.files)"), text)
    }

    func testAProblemReasonLosesQuotedNamesAndPaths() {
        let history = [
            record("problem.trash", ["reason": "The file “wombat.txt” couldn’t be opened.", "count": 2]),
            record("problem.snapshot", ["reason": "failed at /Volumes/Ext/quokka/data.bin"]),
        ]
        let text = report(history: history).text
        XCTAssertFalse(text.contains("wombat"), text)
        XCTAssertFalse(text.contains("quokka"), text)
        XCTAssertTrue(text.contains("trash: The file “…” couldn’t be opened. (2)"), text)
        XCTAssertTrue(text.contains("snapshot: failed at <path>"), text)
    }

    func testTheReportCarriesWhatTheBriefPromises() {
        var stats = ScanStats()
        stats.files = 120; stats.directories = 30; stats.unreadableDirectories = 4
        stats.unscannedDirectories = 2; stats.clonedFiles = 9; stats.hardlinkDuplicates = 3
        stats.elapsed = 2.5
        let history = [
            record("scan", ["roots": 1, "files": 120, "dirs": 30, "ms": 2500.0, "unreadable": 4]),
            record("layout", ["ms": 900.0]),
        ]
        let text = report("Window froze", scan: ProblemReport.Scan(roots: 1, stats: stats),
                          history: history).text
        for expected in ["Version: 0.1.0 (build 7)", "macOS: 15.6.0 (24G84)", "Model: Mac14,2",
                         "Chip: Apple M2 (arm64)", "Memory: 16.0 GB", "Language: English (en)",
                         "Full Disk Access: not granted", "Unreadable folders: 4",
                         "Folders not scanned (stopped early): 2", "Cloned files: 9",
                         "Extra hard links: 3", "Duration: 2.5 s", "Window froze",
                         "scan: 1 runs", "layout: 1 runs", "Last crash\n----------\nNone recorded."] {
            XCTAssertTrue(text.contains(expected), "missing \(expected) in\n\(text)")
        }
    }

    // MARK: - The GitHub link

    func testAShortReportFitsInTheLink() throws {
        let issue = report("Window froze\nafter opening Copies").githubIssue()
        XCTAssertNil(issue.clipboard)
        let query = try XCTUnwrap(URLComponents(url: issue.url, resolvingAgainstBaseURL: false)?.queryItems)
        let fields = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(fields["template"], "bug.yml")
        XCTAssertEqual(fields["title"], "Window froze")
        XCTAssertEqual(fields["what"], "Window froze\nafter opening Copies")
        XCTAssertEqual(fields["version"], "0.1.0 (build 7)")
        XCTAssertTrue(fields["environment"]?.contains("Mac14,2") ?? false)
        XCTAssertTrue(fields["logs"]?.contains("Full Disk Access") ?? false)
    }

    func testAPlusSurvivesTheLink() throws {
        let url = report("C++ and a+b").githubIssue().url
        let what = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "what" }?.value
        XCTAssertEqual(what, "C++ and a+b")
        XCTAssertFalse(url.absoluteString.contains("+"))
    }

    func testLongDiagnosticsMoveToTheClipboard() throws {
        let history = (0..<10).map { record("problem.p\($0)", ["reason": .text(String(repeating: "x", count: 900))]) }
        let r = report("Short description", history: history)
        let issue = r.githubIssue()
        XCTAssertLessThanOrEqual(issue.url.absoluteString.count, ProblemReport.urlLimit)
        XCTAssertEqual(issue.clipboard, r.diagnostics)
        let logs = URLComponents(url: issue.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "logs" }?.value ?? ""
        XCTAssertTrue(logs.contains("clipboard"), logs)
        let what = URLComponents(url: issue.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "what" }?.value
        XCTAssertEqual(what, "Short description")
    }

    func testALongDescriptionPutsTheWholeReportOnTheClipboard() {
        let r = report(String(repeating: "word ", count: 3000))
        let issue = r.githubIssue()
        XCTAssertLessThanOrEqual(issue.url.absoluteString.count, ProblemReport.urlLimit)
        XCTAssertEqual(issue.clipboard, r.text)
        XCTAssertLessThanOrEqual(r.githubIssue().url.absoluteString.count, ProblemReport.urlLimit)
    }

    // MARK: - Email

    func testNoSupportAddressMeansNoEmailRoute() {
        XCTAssertNil(ProblemReport.supportEmail(nil))
        XCTAssertNil(ProblemReport.supportEmail([:]))
        XCTAssertNil(ProblemReport.supportEmail(["DMSupportEmail": ""]))
        XCTAssertNil(ProblemReport.supportEmail(["DMSupportEmail": "   "]))
        XCTAssertEqual(ProblemReport.supportEmail(["DMSupportEmail": " help@example.com "]), "help@example.com")
    }

    func testTheSystemIsReadFromTheBundleAndSysctl() {
        let s = ProblemReport.System.current(language: "en", fullDiskAccess: true,
                                             info: ["CFBundleShortVersionString": "1.2.3",
                                                    "CFBundleVersion": "45"])
        XCTAssertEqual(s.appVersion, "1.2.3")
        XCTAssertEqual(s.build, "45")
        XCTAssertNotEqual(s.model, "unknown")
        XCTAssertGreaterThan(s.memoryBytes, 0)
        XCTAssertEqual(ProblemReport.System.current(language: "en", fullDiskAccess: true, info: nil).appVersion,
                       "development build")
    }
}
