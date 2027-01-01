import Foundation
@_spi(Testing) @testable import PlayerSync

extension PlayerBookmarksStore {
    init(suite: String, overflowDirectory: URL? = nil) {
        let defaults = UserDefaults(suiteName: suite)!
        if let overflowDirectory {
            self.init(userDefaults: defaults, overflowDirectory: overflowDirectory)
        } else {
            self.init(userDefaults: defaults, databaseURL: Self.testURL(suite))
        }
    }

    private static func testURL(_ suite: String) -> URL {
        URL.temporaryDirectory.appendingPathComponent(suite + ".sqlite")
    }

    static func cleanUp(suite: String) {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: testURL(suite))
    }
}
