import Foundation
import XCTest

final class LaunchCleanupPeriodicTests: XCTestCase {

    func testConfigureZeroDiskURLCacheDisablesDiskCapacity() {
        let original = URLCache.shared
        defer { URLCache.shared = original }

        LaunchCleanup.configureZeroDiskURLCache(memoryCapacity: 2 * 1024 * 1024)

        XCTAssertEqual(URLCache.shared.diskCapacity, 0)
        XCTAssertEqual(URLCache.shared.memoryCapacity, 2 * 1024 * 1024)
    }

    func testPeriodicCleanersCoverTmpAndScratchDirectories() {
        let names = Set(LaunchCleanup.periodic.map(\.name))
        XCTAssertTrue(names.contains("TmpFileCleaner"))
        XCTAssertTrue(names.contains("ScratchDirectoryCleaner"))
        XCTAssertFalse(names.contains("EditorSourceCleaner"), "Active editor sources should only sweep on launch")
    }

    func testScheduleAndStopPeriodicSweepDoesNotCrash() {
        LaunchCleanup.schedulePeriodicSweep(interval: 3600)
        LaunchCleanup.schedulePeriodicSweep(interval: 3600)
        LaunchCleanup.stopPeriodicSweep()
        LaunchCleanup.stopPeriodicSweep()
    }

    func testInfoPlistDisablesAutomaticAndSuddenTermination() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("macshot/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        XCTAssertEqual(plist["NSSupportsAutomaticTermination"] as? Bool, false)
        XCTAssertEqual(plist["NSSupportsSuddenTermination"] as? Bool, false)
    }
}
