import XCTest
@testable import DiskMapScan
@testable import DiskMapReports

/// Files that share their blocks are counted for what they hold, not for what
/// each name reports, and are not offered as copies worth removing.
///
/// Every name of an APFS clone reports the full allocation. Measured on a
/// real disk: 69 clones of one application, 113.5 GB by name, 4.6 GB held.
final class CloneAccountingTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmclone-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    private func write(_ path: String, _ bytes: Int, fill: UInt8 = 7) throws {
        try fm.createDirectory(at: url(path).deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try Data(repeating: fill, count: bytes).write(to: url(path))
    }

    /// A clone the way the Finder's Duplicate makes one. Skips where the
    /// volume holding the temporary folder cannot.
    private func clone(_ from: String, _ to: String) throws {
        try fm.createDirectory(at: url(to).deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        guard clonefile(url(from).path, url(to).path, 0) == 0 else {
            throw XCTSkip("this volume cannot clone a file (errno \(errno))")
        }
    }

    private func allocated(_ path: String) -> Int64 {
        var info = stat()
        lstat(url(path).path, &info)
        return Int64(info.st_blocks) * 512
    }

    private func scan() -> ScanResult { DiskScanner().scan(ScanOptions(rootPath: root.path)) }

    private func flags(_ result: ScanResult, _ path: String) throws -> NodeFlags {
        result.store.flagSet(try XCTUnwrap(result.store.find(path: url(path).path)))
    }

    func testAClonedPairIsCountedOnce() throws {
        try write("a/big.bin", 3_000_000)
        try clone("a/big.bin", "b/big.bin")
        try write("c/plain.bin", 1_000_000)

        let result = scan()

        XCTAssertEqual(result.stats.totalPhysical, allocated("a/big.bin") + allocated("c/plain.bin"),
                       "the pair holds its blocks once")
        XCTAssertEqual(result.stats.clonedFiles, 2)
        XCTAssertEqual(result.stats.cloneSharedBytes, allocated("a/big.bin"))
        XCTAssertTrue(try flags(result, "a/big.bin").contains(.cloned), "the original shares them too")
        XCTAssertTrue(try flags(result, "b/big.bin").contains(.cloned))
        XCTAssertFalse(try flags(result, "c/plain.bin").contains(.cloned))
    }

    /// A clone that is written to stops being one the volume counts — it
    /// reports a single sharer, itself — while most of its blocks are still
    /// the original's. Nothing says who holds them, so its size stays whole;
    /// what can be done is not to offer it as a copy worth removing.
    func testACloneWrittenToSinceIsStillNotOfferedAsACopy() throws {
        try write("a/big.bin", 3_000_000)
        try clone("a/big.bin", "b/big.bin")
        let handle = try FileHandle(forUpdating: url("b/big.bin"))
        try handle.seek(toOffset: 100)
        try handle.write(contentsOf: Data("XXXX".utf8))
        try handle.synchronize()
        try handle.close()

        let result = scan()
        let files = Duplicates.find(store: result.store, root: 0, minimumSize: 100_000)

        XCTAssertTrue(try flags(result, "b/big.bin").contains(.cloned))
        XCTAssertTrue(try flags(result, "a/big.bin").contains(.cloned))
        XCTAssertTrue(files.isEmpty, "same name, same length, and nearly all the same blocks")
        XCTAssertLessThanOrEqual(result.stats.totalPhysical,
                                 allocated("a/big.bin") + allocated("b/big.bin"))
    }

    func testClonesAreNotOfferedAsCopies() throws {
        try write("a/one.bin", 1_500_000)
        try write("a/two.bin", 1_200_000, fill: 3)
        try clone("a/one.bin", "b/one.bin")
        try clone("a/two.bin", "b/two.bin")
        // And a pair that really is two sets of bytes.
        try write("c/real.bin", 1_100_000, fill: 5)
        try write("d/real.bin", 1_100_000, fill: 5)

        let store = scan().store
        let folders = FolderMatches.find(store: store, root: 0, minimumSize: 100_000)
        let files = Duplicates.find(store: store, root: 0, minimumSize: 100_000,
                                    insideMatched: folders)

        let cloned = try XCTUnwrap(folders.first { store.name($0.nodes[0]) == "a" },
                                   "the two folders still match: they are the same")
        XCTAssertEqual(cloned.reclaimable, 0, "removing a clone was priced as freeing its size")
        XCTAssertGreaterThan(cloned.cloned, 0)
        XCTAssertFalse(files.contains { $0.name == "one.bin" || $0.name == "two.bin" })

        let real = files.filter { $0.name == "real.bin" }.map(\.reclaimable)
            + folders.filter { store.name($0.nodes[0]) == "c" }.map(\.reclaimable)
        XCTAssertEqual(real, [allocated("c/real.bin")], "a real copy is still worth its size")
        XCTAssertEqual(Duplicates.reclaimable(store: store, folders: folders, files: files),
                       allocated("c/real.bin"))
    }

    /// A system that does not know an attribute refuses the whole listing.
    /// The reader has to give the attribute up, not the directory.
    func testAnAttributeTheSystemRefusesDoesNotStopTheListing() throws {
        try write("one.bin", 1000)
        try write("two.bin", 2000)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        let reader = BulkReader(extendedAttributes: 0x0000_2000)   // outside the valid mask

        var names: [String] = []
        let status = reader.enumerate(dirFD: fd) { e in
            names.append(String(decoding: UnsafeRawBufferPointer(start: e.name, count: e.nameLen),
                                as: UTF8.self))
        }

        XCTAssertEqual(status, 0)
        XCTAssertEqual(names.sorted(), ["one.bin", "two.bin"])
        XCTAssertFalse(reader.extended, "the refusal was not what this exercised")
    }
}
