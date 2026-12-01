import CoreServices
import Foundation
import DiskMapScan

/// Questions about what is *in* files, asked of the index rather than of the
/// files.
///
/// A fixed set rather than a predicate field. Someone clearing space asks a
/// handful of things — where are the big photos, what are these long
/// recordings, how many screenshots have I kept — and a query language would
/// make them learn Spotlight's attribute names to ask any of them.
public enum ContentQuestion: String, CaseIterable, Sendable, Identifiable {
    case any
    case largePictures
    case longRecordings
    case screenshots
    case olderThanFiveYears

    public var id: String { rawValue }

    /// Nil for `any`, which is not a question.
    ///
    /// `olderThanFiveYears` is counted from now rather than written as a year,
    /// so the menu does not quietly become wrong in January.
    public func predicate(now: Date = Date()) -> String? {
        switch self {
        case .any:
            return nil
        case .largePictures:
            return "kMDItemPixelWidth >= 2000 || kMDItemPixelHeight >= 2000"
        case .longRecordings:
            return "kMDItemDurationSeconds >= 600"
        case .screenshots:
            return "kMDItemIsScreenCapture == 1"
        case .olderThanFiveYears:
            let cutoff = now.addingTimeInterval(-5 * 365 * 86_400)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            // Narrowed to things that were *taken* rather than merely written.
            // Without the second clause this matches every source file in every
            // old checkout — two hundred thousand of them on this machine —
            // which is a slow way to answer a question nobody asked.
            return "kMDItemContentCreationDate < $time.iso(\(formatter.string(from: cutoff)))"
                + " && (kMDItemPixelWidth > 0 || kMDItemDurationSeconds > 0)"
        }
    }
}

/// One question, asked once, of the whole index.
///
/// The measurement that decided this shape: the same 208,308 files cost 333
/// seconds asked one at a time and about nine seconds asked as a query. Asking
/// per file scales with the size of the tree; asking as a query scales with the
/// number of matches. So a whole-tree content filter is never a sweep — it is
/// one query, and then an intersection with the tree that has been scanned.
public enum SpotlightQuery {
    /// Paths the index says match, under the given roots, waiting as long as
    /// the index takes. For a benchmark; anything a person waits on goes
    /// through `ask`, which has a deadline.
    ///
    /// Synchronous on purpose: the caller is already off the main thread and a
    /// live-updating query would be answering a question nobody is still
    /// asking. Bounded by `limit` because a predicate can match millions and
    /// the intersection only needs as many as the table will show.
    ///
    /// The asynchronous form is not a way round the wait: on 2026-12-01, with
    /// the index busy, an asynchronous query gathered nothing in 30 s with the
    /// run loop running and `mdfind` gave nothing in 120 s, while this
    /// synchronous form answered the same question in 0.06 s.
    public static func paths(matching predicate: String, under roots: [String],
                             limit: Int = 50_000) -> [String] {
        // No roots means no scope, and no scope means the whole index — every
        // volume, every home folder, answers about files nobody scanned. The
        // question is always "what is inside the tree on screen".
        guard !predicate.isEmpty, limit > 0, !roots.isEmpty else { return [] }
        let span = Telemetry.begin("spotlight.query")
        guard let query = MDQueryCreate(nil, predicate as CFString, nil, nil) else {
            span.end(["matches": .int(0)])
            return []
        }
        MDQuerySetSearchScope(query, roots as CFArray, 0)
        // Synchronous: gather everything, then stop. Without this the query
        // stays live and keeps a callback alive for a screen that has moved on.
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else {
            span.end(["matches": .int(0)])
            return []
        }
        MDQueryDisableUpdates(query)
        defer { MDQueryStop(query) }

        let found = MDQueryGetResultCount(query)
        var out: [String] = []
        out.reserveCapacity(min(found, limit))
        for index in 0..<min(found, limit) {
            // One MDItem per result, which costs a few hundred microseconds
            // each. `MDQueryGetAttributeValueOfResultAtIndex` is documented as
            // the cheaper way and was tried both with and without the path in
            // the query's value-list attributes; it returned nothing either
            // way, so this is the accessor that actually answers. The cost is
            // why `limit` exists and why the questions are narrow.
            let raw = MDQueryGetResultAtIndex(query, index)
            let item = unsafeBitCast(raw, to: MDItem?.self)
            guard let item,
                  let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            out.append(path)
        }
        span.end(["matched": .int(Int64(found)), "returned": .int(Int64(out.count))],
                 minMilliseconds: 100)
        return out
    }
}

/// What came of asking the index.
public enum SpotlightAnswer: Sendable, Equatable {
    case matched([String])
    /// The index did not answer before the deadline. Not "nothing matched".
    case noAnswer
    /// The question was withdrawn before the answer came.
    case cancelled
}

public extension SpotlightQuery {
    /// How long a person is kept waiting for the index. A query over 208,308
    /// matches took about nine seconds; the owner's telemetry has the 95th
    /// percentile at 53.9 s, and a busy index has held one for over ten
    /// minutes. A question still unanswered here is put to the person as
    /// that, with a way to ask again, which joins the answer still coming.
    static let defaultDeadline: TimeInterval = 30

    /// What asks the index. `paths` in the app; something slower in a test.
    typealias Runner = @Sendable (_ predicate: String, _ roots: [String], _ limit: Int) -> [String]

    /// The same question as `paths`, with a deadline and a way to withdraw it.
    ///
    /// Spotlight cannot be interrupted: a synchronous query runs until the
    /// index answers, and stopping it from another thread is not something its
    /// header promises. So the query runs on a queue of its own and this waits
    /// for it, in slices short enough to notice `cancel`, until `deadline`.
    /// What it leaves behind is bounded: queries run one at a time, a question
    /// nobody is waiting for any more is not started, and asking a question
    /// that is still being answered waits for that answer instead of putting
    /// it to the index a second time.
    static func ask(_ predicate: String, under roots: [String], limit: Int = 50_000,
                    deadline: TimeInterval = defaultDeadline, cancel: CancelToken? = nil,
                    runner: @escaping Runner = { paths(matching: $0, under: $1, limit: $2) })
        -> SpotlightAnswer {
        guard !predicate.isEmpty, limit > 0, !roots.isEmpty else { return .matched([]) }
        let flight = Flight.join(Flight.Key(predicate: predicate, roots: roots, limit: limit),
                                 runner)
        let end = DispatchTime.now() + deadline
        while true {
            if cancel?.isCancelled == true { flight.leave(); return .cancelled }
            let now = DispatchTime.now()
            if now >= end {
                flight.leave()
                Telemetry.record("spotlight.unanswered",
                                 ["deadlineSeconds": .int(Int64(deadline))])
                return .noAnswer
            }
            if flight.done.wait(timeout: min(end, now + .milliseconds(50))) == .success {
                return .matched(flight.take())
            }
        }
    }

    /// Whether the index knows anything at all about this place, or nil when
    /// it did not say in time.
    ///
    /// An empty answer and an unanswerable question look identical otherwise,
    /// and they mean opposite things: no screenshots here, or no index here.
    /// One match is enough to tell them apart, so the query is bounded to one.
    static func isIndexed(_ root: String, deadline: TimeInterval = defaultDeadline,
                          cancel: CancelToken? = nil) -> Bool? {
        switch ask("kMDItemContentType == \"*\"", under: [root], limit: 1,
                   deadline: deadline, cancel: cancel) {
        case .matched(let found): return !found.isEmpty
        case .noAnswer, .cancelled: return nil
        }
    }
}

/// One question on its way through the index, shared by everyone waiting
/// for it.
private final class Flight: @unchecked Sendable {
    struct Key: Hashable {
        let predicate: String
        let roots: [String]
        let limit: Int
    }

    /// Left once, when the answer is in. A group rather than a semaphore so
    /// that any number of waiters can see it.
    let done = DispatchGroup()
    private let key: Key
    private var waiting = 0
    private var answer: [String] = []
    private var finished: DispatchTime?

    private init(_ key: Key) { self.key = key }

    /// Everything below is guarded by this one lock.
    private static let lock = NSLock()
    private static var current: [Key: Flight] = [:]
    /// One query at a time: a busy index answers no faster for being asked
    /// twice, and a stuck query holds one thread rather than one per question.
    private static let queue = DispatchQueue(label: "diskmap.spotlight", qos: .userInitiated)
    /// How long an answer that arrived after everyone stopped waiting is kept
    /// for someone asking again.
    private static let keptFor: DispatchTimeInterval = .seconds(120)

    static func join(_ key: Key, _ runner: @escaping SpotlightQuery.Runner) -> Flight {
        lock.lock(); defer { lock.unlock() }
        if let flight = current[key] {
            let stale = flight.finished.map { DispatchTime.now() > $0 + keptFor } ?? false
            if !stale { flight.waiting += 1; return flight }
        }
        let flight = Flight(key)
        flight.waiting = 1
        flight.done.enter()
        current[key] = flight
        queue.async { flight.run(runner) }
        return flight
    }

    private func run(_ runner: SpotlightQuery.Runner) {
        Self.lock.lock()
        let unwanted = waiting == 0
        if unwanted, Self.current[key] === self { Self.current[key] = nil }
        Self.lock.unlock()

        let found = unwanted ? [] : runner(key.predicate, key.roots, key.limit)

        Self.lock.lock()
        answer = found
        finished = DispatchTime.now()
        Self.lock.unlock()
        done.leave()
    }

    /// The waiter gave up. A query that has started goes on regardless.
    func leave() {
        Self.lock.lock(); waiting -= 1; Self.lock.unlock()
    }

    /// The answer, to a waiter that saw `done`. A taken answer is not handed
    /// to the next question: files change, so that one asks the index again.
    func take() -> [String] {
        Self.lock.lock(); defer { Self.lock.unlock() }
        waiting -= 1
        if Self.current[key] === self { Self.current[key] = nil }
        return answer
    }
}
