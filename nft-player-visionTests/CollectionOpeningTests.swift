import SwiftUI
import XCTest
@testable import nft_player_vision

nonisolated final class CollectionOpeningTests: XCTestCase {
    @MainActor
    func testPreparationAndRetryLeaveThePlayerSurfaceEmptyUntilFailure() async {
        let preparation = CollectionPreparationState()
        func contentSize() -> CGSize {
            let host = UIHostingController(rootView: CollectionOpeningErrorView(preparation: preparation))
            return host.sizeThatFits(in: CGSize(width: 720, height: 540))
        }

        var retried = false
        let prepared = await preparation.prepare(
            collectionId: "missing",
            operation: { _ in
                XCTAssertTrue(preparation.isLoading)
                XCTAssertEqual(contentSize(), .zero)
                throw URLError(.notConnectedToInternet)
            },
            isCurrent: { true },
            retry: { retried = true }
        )
        XCTAssertFalse(prepared)
        XCTAssertGreaterThan(contentSize().height, 0)
        preparation.retry()
        XCTAssertTrue(retried)
        XCTAssertEqual(contentSize(), .zero)
    }
}
