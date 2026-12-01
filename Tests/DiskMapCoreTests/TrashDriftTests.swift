import XCTest
import DiskMapCore
@testable import DiskMapScan
@testable import DiskMapActions

/// What happens between the review screen appearing and the button being
/// pressed. Everything here goes to the Trash, so nothing is unrecoverable —
/// but a plan is a description of the files that were there.
final class TrashDriftTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var trashed: [URL] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmdrift-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for url in trashed { try? fm.removeItem(at: url) }
        trashed = []
        if let root { try? fm.removeItem(at: root) }
    }

    func testAnItemThatChangedSincePlanningIsNotTrashed() throws {
        let doomed = root.appendingPathComponent("doomed.bin")
        try Data(repeating: 1, count: 400).write(to: doomed)

        // What the plan saw.
        var seen = stat()
        XCTAssertEqual(lstat(doomed.path, &seen), 0)
        let target = FileActions.Target(
            url: doomed, node: 7, bytes: 400, isFolder: false, length: 400,
            modified: Int32(truncatingIfNeeded: seen.st_mtimespec.tv_sec))

        // Something else takes its place while the screen is up.
        try fm.removeItem(at: doomed)
        try Data(repeating: 9, count: 90_000).write(to: doomed)

        let (done, failures) = try FileActions.moveToTrash([target])
        for item in done { if let url = item.trashURL { trashed.append(url) } }
        XCTAssertTrue(fm.fileExists(atPath: doomed.path),
                      "the file at that path is not the one the plan described, and it has "
                      + "been moved to the Trash anyway")
        XCTAssertEqual(failures.count, 1)
    }

    /// The ordinary case still has to work: an item that is what it was still
    /// goes to the Trash.
    func testAnItemThatIsStillItselfGoes() throws {
        let doomed = root.appendingPathComponent("doomed.bin")
        try Data(repeating: 1, count: 400).write(to: doomed)
        var seen = stat()
        XCTAssertEqual(lstat(doomed.path, &seen), 0)

        let (done, failures) = try FileActions.moveToTrash([
            FileActions.Target(url: doomed, node: 7, bytes: 400, isFolder: false, length: 400,
                               modified: Int32(truncatingIfNeeded: seen.st_mtimespec.tv_sec))])
        for item in done { if let url = item.trashURL { trashed.append(url) } }
        XCTAssertEqual(failures.count, 0, "\(failures)")
        XCTAssertEqual(done.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: doomed.path))
    }

    /// A folder is checked on its kind and its date; its size is a subtree
    /// total that cannot be re-read for the price of one `lstat`.
    func testAFolderThatGainedAFileSincePlanningIsNotTrashed() throws {
        let album = root.appendingPathComponent("album")
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100).write(to: album.appendingPathComponent("one.bin"))
        var seen = stat()
        XCTAssertEqual(lstat(album.path, &seen), 0)
        let target = FileActions.Target(
            url: album, node: 3, bytes: 100, isFolder: true, length: -1,
            modified: Int32(truncatingIfNeeded: seen.st_mtimespec.tv_sec))

        // Anything landing in the folder moves its date.
        Thread.sleep(forTimeInterval: 1.1)
        try Data(repeating: 2, count: 100).write(to: album.appendingPathComponent("two.bin"))

        let (done, failures) = try FileActions.moveToTrash([target])
        for item in done { if let url = item.trashURL { trashed.append(url) } }
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: album.path),
                      "a folder that gained a file since the plan was made went to the Trash "
                      + "with the new file inside it")
    }

    /// The scan measures a file as all of its forks (`ATTR_FILE_TOTALSIZE`),
    /// and the target is described from the scan. `st_size` is the data fork
    /// alone, so a file with a resource fork read as "its size changed" on
    /// every attempt: it could never be moved to the Trash, by this route or
    /// by a sync step, and the user was told to look again at a file nothing
    /// had touched.
    func testAFileWithAResourceForkCanBeTrashed() throws {
        let forked = root.appendingPathComponent("forked.txt")
        try Data(repeating: 1, count: 17).write(to: forked)
        let fork = [UInt8](repeating: 7, count: 300)
        XCTAssertEqual(setxattr(forked.path, XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, 0), 0)

        let store = DiskScanner().scan(ScanOptions(rootPath: root.path)).store
        let node = try XCTUnwrap(store.find(path: forked.path))
        XCTAssertEqual(store.totalLogical[Int(node)], 317, "the scan counts both forks")

        // Described exactly as `AppModel.performTrash` describes it.
        let (done, failures) = try FileActions.moveToTrash([
            FileActions.Target(url: store.url(node), node: node,
                               bytes: store.totalPhysical[Int(node)], isFolder: false,
                               length: store.totalLogical[Int(node)],
                               modified: store.mtime[Int(node)])])
        for item in done { if let url = item.trashURL { trashed.append(url) } }
        XCTAssertEqual(failures.map(\.errorDescription), [], "a file nothing touched was refused")
        XCTAssertFalse(fm.fileExists(atPath: forked.path))
    }

    /// Undo reports what it restored, and the caller counts a success per item
    /// that did not throw. So a restore that quietly does nothing is a restore
    /// that gets counted — "restored 12 items" with twelve items still in the
    /// Trash, and no way to tell from the screen.
    func testARestoreWithNowhereToRestoreFromIsAFailure() throws {
        let item = TrashedItem(originalURL: root.appendingPathComponent("gone.bin"),
                               trashURL: nil, bytesFreed: 400, node: 7)
        XCTAssertThrowsError(try FileActions.restore(item),
                             "reported success without moving anything")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("gone.bin").path))
    }

    /// The ordinary round trip, which nothing covered on its own.
    func testTrashThenRestorePutsItBack() throws {
        let doomed = root.appendingPathComponent("doomed.bin")
        try Data(repeating: 1, count: 400).write(to: doomed)
        var seen = stat()
        XCTAssertEqual(lstat(doomed.path, &seen), 0)
        let (done, failures) = try FileActions.moveToTrash([
            FileActions.Target(url: doomed, node: 7, bytes: 400, isFolder: false, length: 400,
                               modified: Int32(truncatingIfNeeded: seen.st_mtimespec.tv_sec))])
        XCTAssertEqual(failures.count, 0, "\(failures)")
        let item = try XCTUnwrap(done.first)
        XCTAssertFalse(fm.fileExists(atPath: doomed.path))

        try FileActions.restore(item)
        XCTAssertTrue(fm.fileExists(atPath: doomed.path), "undo did not put it back")
        XCTAssertEqual(try Data(contentsOf: doomed).count, 400)
    }


    /// Undo puts a file back at a path it no longer owns. Something else can be
    /// standing there — the point of the check is that undo is not allowed to
    /// be the thing that destroys it.
    func testARestoreOntoAnOccupiedPathDoesNotOverwriteIt() throws {
        let doomed = root.appendingPathComponent("doomed.bin")
        try Data(repeating: 1, count: 400).write(to: doomed)
        var seen = stat()
        XCTAssertEqual(lstat(doomed.path, &seen), 0)
        let (done, _) = try FileActions.moveToTrash([
            FileActions.Target(url: doomed, node: 7, bytes: 400, isFolder: false, length: 400,
                               modified: Int32(truncatingIfNeeded: seen.st_mtimespec.tv_sec))])
        let item = try XCTUnwrap(done.first)
        if let url = item.trashURL { trashed.append(url) }

        // Somebody else takes the name while the item sits in the Trash.
        try Data(repeating: 9, count: 12_345).write(to: doomed)

        XCTAssertThrowsError(try FileActions.restore(item))
        XCTAssertEqual(try Data(contentsOf: doomed).count, 12_345,
                       "undo overwrote the file that was standing there")
    }

    /// A name that is not UTF-8 exists only on a share another system
    /// serves, and there macOS answers "the file doesn't exist" about a file
    /// it has just listed (`ForeignNameShareTests` has the setup). What the
    /// user is told has to be the actual reason, and the name has to read the
    /// way the rest of the window shows it rather than as percent escapes.
    func testATrashFailureOnANameThatIsNotUTF8SaysWhy() {
        let name: [UInt8] = Array("caf".utf8) + [0xE9] + Array(".txt".utf8)
        let url = RawPath(bytes: Array("/Volumes/share/".utf8) + name).url(isDirectory: false)
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                              userInfo: [NSLocalizedDescriptionKey: "The file doesn’t exist."])
        let message = FileActionError.failed(url: url, underlying: FileActions.reason(missing, name: name[...]))
            .errorDescription ?? ""
        XCTAssertTrue(message.hasPrefix("Could not move caf\u{FFFD}.txt to Trash"), message)
        XCTAssertTrue(message.contains("not valid UTF-8"), message)
        XCTAssertFalse(message.contains("doesn’t exist"), message)

        // Any other name keeps the system's words.
        XCTAssertEqual(FileActions.reason(missing, name: Array("cafe.txt".utf8)[...]), "The file doesn’t exist.")
    }
}
