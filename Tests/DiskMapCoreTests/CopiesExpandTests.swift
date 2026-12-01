import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan
@testable import DiskMapReports

/// The Copies header opens every match, or closes every one, in one press.
@MainActor
final class CopiesExpandTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmexpand-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }

    private func write(_ path: String, _ bytes: Int) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    private func ready() -> AppModel {
        let model = AppModel()
        model.adopt(LiveTree(result: DiskScanner().scan(ScanOptions(rootPath: root.path))))
        return model
    }


    // MARK: - Copies: every match open or closed at once

    func testEveryMatchOpensAndClosesTogether() throws {
        for name in ["a.bin", "b.bin"] {
            try write("keep/\(name)", 2_000_000 + name.count)
            try write("spare/\(name)", 2_000_000 + name.count)
        }
        try write("x/lone.bin", 3_000_000)
        try write("y/lone.bin", 3_000_000)
        let model = ready()
        model.open(.duplicates)
        model.reports.loadSynchronously(tree: try XCTUnwrap(model.tree), root: 0, physical: true,
                                        includeDuplicates: true, cache: SignatureCache())
        let ids = Set(model.folderMatches.map(\.id) + model.duplicates.map(\.id))
        XCTAssertGreaterThan(ids.count, 1, "not enough matches to open together")
        XCTAssertFalse(model.allMatchesOpen)

        model.setAllMatchesOpen(true)
        XCTAssertEqual(model.reports.openMatches, ids)
        XCTAssertTrue(model.allMatchesOpen)

        model.setAllMatchesOpen(false)
        XCTAssertTrue(model.reports.openMatches.isEmpty)
    }
}
