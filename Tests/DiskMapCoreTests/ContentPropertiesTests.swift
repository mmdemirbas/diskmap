import XCTest
import DiskMapCore
@testable import DiskMapScan

/// Asking the index instead of opening the file, and remembering the answer
/// only for as long as it is still the answer.
///
/// What the index itself says is a property of the machine — a volume with
/// indexing switched off answers for nothing — so nothing here asserts that
/// Spotlight knows anything. What is tested is the part that is ours: the key
/// the answers are cached under, which is where a wrong answer would come from
/// and would be believed.
final class ContentCacheTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmcontent-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    /// A fetcher that counts, and answers with something recognisable.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls: [String] = []
        func fetch(_ path: String) -> ContentProperties {
            lock.lock(); calls.append(path); let n = calls.count; lock.unlock()
            var out = ContentProperties()
            out.indexed = true
            out.pixelWidth = n
            return out
        }
    }

    private func write(_ name: String, _ bytes: Int) throws -> String {
        let url = root.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        return url.path
    }

    func testTheSameFileIsOnlyAskedAboutOnce() throws {
        let counter = Counter()
        let cache = ContentCache(fetch: { counter.fetch($0) })
        let path = try write("a.bin", 10)

        XCTAssertEqual(cache.properties(ofFile: path)?.pixelWidth, 1)
        XCTAssertEqual(cache.properties(ofFile: path)?.pixelWidth, 1)
        XCTAssertEqual(counter.calls.count, 1)
    }

    /// The answer describes the bytes, so it stops being the answer when the
    /// bytes change. A cache that could not see that would keep showing the
    /// dimensions of a picture that has been replaced.
    func testChangingTheFileMakesTheAnswerStale() throws {
        let counter = Counter()
        let cache = ContentCache(fetch: { counter.fetch($0) })
        let path = try write("a.bin", 10)
        _ = cache.properties(ofFile: path)

        // Same path, different content and a different length.
        try Data(count: 5_000).write(to: URL(fileURLWithPath: path))

        XCTAssertEqual(cache.properties(ofFile: path)?.pixelWidth, 2,
                       "the cache answered for bytes that are no longer there")
        XCTAssertEqual(counter.calls.count, 2)
    }

    /// A path is not an identity: one can be renamed onto another file. The key
    /// is what the filesystem calls the file, not what it is called today.
    func testTwoDifferentFilesDoNotShareAnAnswer() throws {
        let counter = Counter()
        let cache = ContentCache(fetch: { counter.fetch($0) })
        let a = try write("a.bin", 10)
        let b = try write("b.bin", 20)

        XCTAssertEqual(cache.properties(ofFile: a)?.pixelWidth, 1)
        XCTAssertEqual(cache.properties(ofFile: b)?.pixelWidth, 2)
        XCTAssertEqual(cache.count, 2)
    }

    /// Nothing there at all is a different answer from nothing to say, and the
    /// caller has to be able to tell them apart.
    func testAMissingFileIsNotAnEmptyAnswer() {
        let counter = Counter()
        let cache = ContentCache(fetch: { counter.fetch($0) })
        XCTAssertNil(cache.properties(ofFile: root.appendingPathComponent("nope").path))
        XCTAssertTrue(counter.calls.isEmpty, "the index was asked about a file that is not there")
    }

    func testTheCacheStopsGrowing() throws {
        let counter = Counter()
        let cache = ContentCache(limit: 3, fetch: { counter.fetch($0) })
        for i in 0..<10 { _ = cache.properties(ofFile: try write("f\(i).bin", i + 1)) }
        XCTAssertEqual(cache.count, 3)
    }

    // MARK: - What an answer means

    /// An unindexed volume answers for nothing, and that must not look like a
    /// file with no properties.
    func testNotIndexedIsNotTheSameAsNothingToSay() {
        var nothingKnown = ContentProperties()
        XCTAssertFalse(nothingKnown.indexed)
        XCTAssertTrue(nothingKnown.isEmpty)

        var knownButPlain = ContentProperties()
        knownButPlain.contentType = "public.plain-text"
        knownButPlain.indexed = true
        XCTAssertTrue(knownButPlain.isEmpty, "a text file has none of these properties")
        XCTAssertTrue(knownButPlain.indexed, "but the index does know it")

        nothingKnown.pixelWidth = 4
        XCTAssertFalse(nothingKnown.isEmpty)
        knownButPlain.durationSeconds = 12
        XCTAssertFalse(knownButPlain.isEmpty)
    }

    /// A query with nowhere to look would ask about the whole machine — every
    /// volume, every home folder — and answer about files nobody scanned.
    func testAQueryWithNoScopeAsksNothing() {
        XCTAssertTrue(SpotlightQuery.paths(matching: "kMDItemPixelWidth > 0", under: []).isEmpty)
    }

    /// The probe that tells "nothing matched" from "nothing to match against"
    /// is a query of its own, and a query with a predicate the index rejects
    /// would answer "not indexed" for every folder on the machine — turning a
    /// true empty answer into a false explanation.
    func testTheIndexProbeAgreesWithTheIndex() throws {
        let known = "/System/Library/CoreServices/Finder.app"
        guard try answered(within: 30, { Spotlight.properties(ofFile: known) }).indexed else {
            throw XCTSkip("this volume is not indexed, so there is nothing to agree with")
        }
        guard let indexed = SpotlightQuery.isIndexed("/System/Library/CoreServices",
                                                     deadline: 30) else {
            throw XCTSkip("Spotlight did not answer the probe within 30 s; the index is busy, "
                          + "so there is nothing to agree with")
        }
        XCTAssertTrue(indexed, "the probe says an indexed folder is not indexed")
    }

    /// The real index, on whatever machine this runs on. Not an assertion about
    /// what it knows — that is the machine's business — only that asking it
    /// costs what the design assumed. Skipped rather than failed where the
    /// volume is not indexed, because that is a true answer too.
    func testAskingTheRealIndexIsFastEnoughToDoWhileSomebodyWatches() throws {
        let path = "/System/Library/CoreServices/Finder.app"
        guard try answered(within: 30, { Spotlight.properties(ofFile: path) }).indexed else {
            throw XCTSkip("this volume is not indexed, so there is nothing to time")
        }
        let began = DispatchTime.now()
        try answered(within: 30) { for _ in 0..<20 { _ = Spotlight.properties(ofFile: path) } }
        let each = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds)
            / 20 / 1_000_000
        XCTAssertLessThan(each, 50, "asking the index took \(each)ms per file")
    }

    /// Runs a call into the real index with a deadline. The index can stop
    /// answering for minutes while it is busy — a sample of a hung run showed
    /// both tests above inside `MDQueryExecute` for over ten minutes — and
    /// that is the machine's state, not a defect here, so it is a skip that
    /// says so. Not a retry: the next attempt would wait on the same index.
    /// The call is left running on its own thread when it overstays; there is
    /// no way to take a question back from Spotlight.
    @discardableResult
    private func answered<T>(within seconds: Double, _ call: @escaping () -> T) throws -> T {
        let box = AnswerBox<T>()
        let done = DispatchSemaphore(value: 0)
        Thread { box.value = call(); done.signal() }.start()
        guard done.wait(timeout: .now() + seconds) == .success, let value = box.value else {
            throw XCTSkip("Spotlight did not answer within \(Int(seconds)) s; the index is busy")
        }
        return value
    }

    // MARK: - A question the index does not answer

    /// Stands in for the index: answers only when the test lets it, or after
    /// `cap` seconds, whichever comes first, and counts how often it was asked.
    private final class SlowIndex: @unchecked Sendable {
        private let lock = NSLock()
        private let release = DispatchSemaphore(value: 0)
        private var asked = 0
        let answer: [String]
        let cap: Double
        init(answer: [String] = ["/somewhere/match.jpg"], cap: Double = 5) {
            self.answer = answer; self.cap = cap
        }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return asked }
        func letItAnswer() { release.signal() }
        var runner: SpotlightQuery.Runner {
            { [self] _, _, _ in
                lock.lock(); asked += 1; lock.unlock()
                _ = release.wait(timeout: .now() + cap)
                return answer
            }
        }
    }

    private func seconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    /// The owner's telemetry has the query at 53.9 s at the 95th percentile,
    /// and a busy index has held one for over ten minutes. Whoever is waiting
    /// gets an answer at the deadline: "the index did not answer".
    func testAQuestionTheIndexDoesNotAnswerIsGivenUpOnAtTheDeadline() {
        let index = SlowIndex()
        defer { index.letItAnswer() }
        let start = DispatchTime.now()
        let answer = SpotlightQuery.ask("deadline-\(UUID())", under: [root.path],
                                        deadline: 0.3, runner: index.runner)
        XCTAssertEqual(answer, .noAnswer)
        XCTAssertLessThan(seconds(since: start), 2, "the wait outlasted its deadline")
    }

    /// A question that changes stops the wait for the old one at once, rather
    /// than leaving a thread waiting on an answer nobody will read.
    func testACancelledQuestionStopsWaiting() {
        let index = SlowIndex()
        defer { index.letItAnswer() }
        let token = CancelToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { token.cancel() }
        let start = DispatchTime.now()
        let answer = SpotlightQuery.ask("cancel-\(UUID())", under: [root.path],
                                        deadline: 30, cancel: token, runner: index.runner)
        XCTAssertEqual(answer, .cancelled)
        XCTAssertLessThan(seconds(since: start), 2, "cancelling did not stop the wait")
    }

    /// Spotlight cannot be told to stop, so a question given up on goes on
    /// being answered. Asking it again joins that answer rather than queueing
    /// the same question behind it, and gets it when it comes.
    func testAskingAgainJoinsTheQuestionStillBeingAnswered() {
        let index = SlowIndex()
        let predicate = "again-\(UUID())"
        XCTAssertEqual(SpotlightQuery.ask(predicate, under: [root.path], deadline: 0.2,
                                          runner: index.runner), .noAnswer)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { index.letItAnswer() }
        XCTAssertEqual(SpotlightQuery.ask(predicate, under: [root.path], deadline: 10,
                                          runner: index.runner), .matched(index.answer))
        XCTAssertEqual(index.calls, 1, "the same question was put to the index twice")
    }

    /// An answer is used once: the next time the question is asked, the index
    /// is asked again, because files change.
    func testAnAnswerIsNotReusedForTheNextQuestion() {
        let index = SlowIndex(cap: 0)
        let predicate = "fresh-\(UUID())"
        XCTAssertEqual(SpotlightQuery.ask(predicate, under: [root.path], runner: index.runner),
                       .matched(index.answer))
        XCTAssertEqual(SpotlightQuery.ask(predicate, under: [root.path], runner: index.runner),
                       .matched(index.answer))
        XCTAssertEqual(index.calls, 2)
    }
}

/// Carries a value out of the thread `answered(within:)` runs a call on.
private final class AnswerBox<T>: @unchecked Sendable { var value: T? }
