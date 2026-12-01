import XCTest
@testable import DiskMapApp
import DiskMapCore
@testable import DiskMapScan
@testable import DiskMapReports

/// The reconciliation sheet's line about APFS clones, from the scan's own figures.
@MainActor
final class ReconciliationCloneTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dmrecon-\(UUID().uuidString)")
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


    // MARK: - The reconciliation sheet's clone line

    func testTheBreakdownCarriesTheScansCloneFigures() throws {
        try write("a/big.bin", 3_000_000)
        let from = root.appendingPathComponent("a/big.bin").path
        try fm.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        guard clonefile(from, root.appendingPathComponent("b/big.bin").path, 0) == 0 else {
            throw XCTSkip("this volume cannot clone a file (errno \(errno))")
        }
        let model = ready()
        let volume = try XCTUnwrap(model.targetedVolumes.first)

        let breakdown = try XCTUnwrap(model.reconciliation(for: volume))

        XCTAssertEqual(breakdown.clonedFiles, 2)
        XCTAssertGreaterThan(breakdown.cloneSharedBytes, 0)
    }
}
