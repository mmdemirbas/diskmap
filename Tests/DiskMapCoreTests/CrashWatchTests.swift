import XCTest
@testable import DiskMapApp

/// Every test here works in its own temporary folder. The real Application
/// Support folder and the real DiagnosticReports folder are never named.
final class CrashWatchTests: XCTestCase {
    private var root: URL!
    private var watch: CrashWatch!
    private var reports: URL { root.appendingPathComponent("DiagnosticReports") }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crashwatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        watch = CrashWatch(directory: root.appendingPathComponent("support"),
                           reportsDirectory: reports, executableName: "DiskMap")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    @discardableResult
    private func writeReport(_ name: String, crashedAt: Date, modified: Date) throws -> URL {
        let url = reports.appendingPathComponent(name)
        try Self.ips(crashedAt: crashedAt).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    static func ips(crashedAt: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        let header = #"{"app_name":"DiskMap","timestamp":"\#(f.string(from: crashedAt))","app_version":"0.1.0","build_version":"1","os_version":"macOS 15.6 (24G84)","bug_type":"309","name":"DiskMap"}"#
        let body = #"""
        {"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP","codes":"0x0000000000000001"},"termination":{"namespace":"SIGNAL","indicator":"Trace/BPT trap: 5"},"asi":{"libswiftCore.dylib":["DiskMap/Scanner.swift:12: Fatal error: Unexpectedly found nil"]},"faultingThread":0,"threads":[{"triggered":true,"queue":"com.apple.main-thread","frames":[{"imageIndex":1,"symbol":"Scanner.scan(_:progress:)","symbolLocation":44},{"imageIndex":0,"imageOffset":4096}]}],"usedImages":[{"name":"libswiftCore.dylib"},{"name":"DiskMap"}]}
        """#
        return header + "\n" + body
    }

    // MARK: - The sentinel

    func testACleanQuitOffersNothing() {
        XCTAssertNil(watch.launch(now: at(0)))
        watch.terminate()
        XCTAssertNil(watch.launch(now: at(60)))
    }

    func testAnUncleanExitIsOfferedOnceAndNeverAgain() {
        XCTAssertNil(watch.launch(now: at(0)))
        // No terminate: the run ended some other way.
        let crash = watch.launch(now: at(60))
        XCTAssertNotNil(crash)
        XCTAssertEqual(crash?.runStarted, at(0))
        XCTAssertTrue(crash?.details.first?.contains("did not quit normally") ?? false)
        watch.terminate()
        XCTAssertNil(watch.launch(now: at(120)), "the same crash came back")
        XCTAssertEqual(watch.lastCrash()?.id, crash?.id, "the report should still include it")
    }

    // MARK: - Crash reports

    func testAReportOfThisAppIsOfferedOnceWithItsSummary() throws {
        XCTAssertNil(watch.launch(now: at(0)))
        watch.terminate()
        try writeReport("DiskMap-2027-01-15-080000.ips", crashedAt: at(30), modified: at(31))
        let crash = try XCTUnwrap(watch.launch(now: at(60)))
        XCTAssertEqual(crash.reportFile, "DiskMap-2027-01-15-080000.ips")
        let text = crash.details.joined(separator: "\n")
        XCTAssertTrue(text.contains("EXC_BREAKPOINT"), text)
        XCTAssertTrue(text.contains("Trace/BPT trap: 5"), text)
        XCTAssertTrue(text.contains("Fatal error: Unexpectedly found nil"), text)
        XCTAssertTrue(text.contains("DiskMap  Scanner.scan(_:progress:) + 44"), text)
        watch.terminate()
        XCTAssertNil(watch.launch(now: at(120)), "the same report was offered twice")
    }

    func testOtherAppsReportsAreIgnored() throws {
        XCTAssertNil(watch.launch(now: at(0)))
        watch.terminate()
        try writeReport("DiskMapFinder-2027-01-15-080000.ips", crashedAt: at(30), modified: at(31))
        try writeReport("Safari-2027-01-15-080000.ips", crashedAt: at(30), modified: at(31))
        try writeReport("DiskMap-2027-01-15-080000.txt", crashedAt: at(30), modified: at(31))
        XCTAssertNil(watch.launch(now: at(60)))
    }

    func testReportsFromBeforeTheFirstLaunchAreNotOffered() throws {
        try writeReport("DiskMap-2020-01-01-000000.ips", crashedAt: at(-90_000), modified: at(-90_000))
        XCTAssertNil(watch.launch(now: at(0)))
    }

    /// The common order of events: the app is relaunched before macOS has
    /// written the report, so the sentinel alone triggers the offer. The report
    /// that arrives afterwards belongs to that crash.
    func testALateReportJoinsTheCrashAlreadyOffered() throws {
        XCTAssertNil(watch.launch(now: at(0)))
        let first = try XCTUnwrap(watch.launch(now: at(60)))
        XCTAssertNil(first.reportFile)
        watch.terminate()
        // Crashed before the relaunch, written after it.
        try writeReport("DiskMap-2027-01-15-080000.ips", crashedAt: at(55), modified: at(70))
        XCTAssertNil(watch.launch(now: at(120)), "one crash was offered twice")
        let last = try XCTUnwrap(watch.lastCrash())
        XCTAssertEqual(last.id, first.id)
        XCTAssertEqual(last.reportFile, "DiskMap-2027-01-15-080000.ips")
        XCTAssertTrue(last.details.joined().contains("EXC_BREAKPOINT"))
    }

    func testASecondCrashIsANewOffer() throws {
        XCTAssertNil(watch.launch(now: at(0)))
        XCTAssertNotNil(watch.launch(now: at(60)))
        try writeReport("DiskMap-2027-01-15-090000.ips", crashedAt: at(90), modified: at(91))
        let second = try XCTUnwrap(watch.launch(now: at(120)))
        XCTAssertEqual(second.reportFile, "DiskMap-2027-01-15-090000.ips")
    }

    // MARK: - MetricKit

    func testADiagnosticForAnOfferedCrashIsAttachedNotOfferedAgain() throws {
        XCTAssertNil(watch.launch(now: at(0)))
        let crash = try XCTUnwrap(watch.launch(now: at(60)))
        let diag = CrashWatch.Diagnostic(time: at(50), lines: ["MetricKit crash diagnostic:"])
        XCTAssertNil(watch.receive([diag], now: at(65)))
        XCTAssertNil(watch.receive([diag], now: at(66)), "the same diagnostic twice")
        let last = try XCTUnwrap(watch.lastCrash())
        XCTAssertEqual(last.id, crash.id)
        XCTAssertEqual(last.details.filter { $0 == "MetricKit crash diagnostic:" }.count, 1)
    }

    func testADiagnosticNothingElseSawIsOfferedOnce() throws {
        XCTAssertNil(watch.launch(now: at(0)))
        let diag = CrashWatch.Diagnostic(time: at(30), lines: ["MetricKit crash diagnostic:"])
        XCTAssertNotNil(watch.receive([diag], now: at(40)))
        XCTAssertNil(watch.receive([diag], now: at(41)))
    }

    func testDiagnosticsOlderThanTheFirstLaunchAreIgnored() {
        XCTAssertNil(watch.launch(now: at(0)))
        let old = CrashWatch.Diagnostic(time: at(-500), lines: ["old"])
        XCTAssertNil(watch.receive([old], now: at(10)))
    }

    // MARK: - Reading reports

    func testATornReportStillYieldsWhatItHas() {
        let summary = CrashWatch.summarize(ips: #"{"timestamp":"2027-01-15 08:00:00.00 +0000","app_version":"0.1.0"}"# + "\n{\"exception\":")
        XCTAssertNotNil(summary.time)
        XCTAssertTrue(summary.lines.contains("App version: 0.1.0"))
    }

    func testTheOlderTextFormatIsSummarised() {
        let text = """
        Process:               DiskMap [123]
        Version:               0.1.0 (1)
        Exception Type:        EXC_BAD_ACCESS (SIGSEGV)
        Crashed Thread:        0

        Thread 0 Crashed:: Dispatch queue: com.apple.main-thread
        0   DiskMap   0x0000000100001000 Scanner.scan + 12
        1   DiskMap   0x0000000100002000 main + 4

        Thread 1:
        0   libsystem_kernel.dylib  0x1 __workq_kernreturn + 8
        """
        let lines = CrashWatch.summarize(crash: text).lines
        XCTAssertTrue(lines.contains { $0.hasPrefix("Exception Type:") })
        XCTAssertTrue(lines.contains { $0.contains("Scanner.scan + 12") })
        XCTAssertFalse(lines.contains { $0.contains("__workq_kernreturn") })
    }
}
