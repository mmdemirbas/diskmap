import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan
@testable import DiskMapReports

/// The tree table's "N more" row pages in the entries past the per-level cap.
@MainActor
final class TreeTablePagingTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmpaging-\(UUID().uuidString)")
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

    private func node(_ model: AppModel, _ path: String) throws -> Int32 {
        try XCTUnwrap(model.tree?.withStore {
            $0.find(path: self.root.appendingPathComponent(path).path)
        })
    }


    // MARK: - The tree table's "N more" row

    func testTheRowsPastTheCapCanBeOpened() throws {
        for i in 0..<5 { try write("many/f\(i).bin", 10_000 * (i + 1)) }
        let model = ready()
        model.map.rowsPerLevel = 2
        model.enter(try node(model, "many"))

        func hidden() -> Int { model.map.rows.first { $0.hiddenSiblings > 0 }?.hiddenSiblings ?? 0 }
        XCTAssertEqual(model.map.rows.filter { $0.hiddenSiblings == 0 }.count, 2)
        XCTAssertEqual(hidden(), 3)

        let truncation = try XCTUnwrap(model.map.rows.first { $0.hiddenSiblings > 0 })
        model.map.showMoreSiblings(of: -truncation.id - 2)
        XCTAssertEqual(model.map.rows.filter { $0.hiddenSiblings == 0 }.count, 4)
        XCTAssertEqual(hidden(), 1)

        model.map.showMoreSiblings(of: -truncation.id - 2)
        XCTAssertEqual(model.map.rows.count, 5, "every entry listed and no truncation row left")

        // Another folder starts from the cap again.
        model.goUp()
        model.enter(try node(model, "many"))
        XCTAssertEqual(hidden(), 3)
    }
}
