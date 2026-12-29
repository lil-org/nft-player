// ∅ 2026 lil org

import CoreGraphics
import XCTest
@testable import PlayerPlayback

final class PlayerBrowserGridSourceCoverageTests: XCTestCase {

    func testDetailCapPartitions119120And121Representations() {
        for representationCount in [119, 120, 121] {
            let representations = (0..<representationCount).map {
                PlayerBrowserGridSourceRepresentation(id: $0, sourceItem: $0)
            }
            let selectedSourceItems = Set(PlayerBrowserGridDetailPlan(
                candidateItemIndices: Array(0..<representationCount),
                anchorItemIndex: representationCount / 2,
                maximumCount: 120
            ).itemIndices)
            let preparedRepresentationIDs = Set(representations.map(\.id))
            let plan = PlayerBrowserGridSourceCoveragePlan(
                representations: representations,
                destinationBySource: Dictionary(uniqueKeysWithValues: selectedSourceItems.map { ($0, $0 + 1_000) }),
                preparedRepresentationIDs: preparedRepresentationIDs
            )

            XCTAssertEqual(
                plan.readyDestinationByRepresentation.count,
                min(representationCount, 120)
            )
            XCTAssertEqual(
                plan.fallbackRepresentationIDs,
                Set(0..<representationCount).subtracting(selectedSourceItems)
            )
            XCTAssertEqual(
                plan.coveredDestinationItems,
                Set(selectedSourceItems.map { $0 + 1_000 })
            )
        }
    }

    func testDuplicateRepresentationsHaveIndependentReadiness() {
        let representations = [
            PlayerBrowserGridSourceRepresentation(id: 1, sourceItem: 7),
            PlayerBrowserGridSourceRepresentation(id: 2, sourceItem: 7),
        ]
        let plan = PlayerBrowserGridSourceCoveragePlan(
            representations: representations,
            destinationBySource: [7: 70],
            preparedRepresentationIDs: [1]
        )

        XCTAssertEqual(plan.readyDestinationByRepresentation, [1: 70])
        XCTAssertEqual(plan.fallbackRepresentationIDs, [2])
        XCTAssertEqual(plan.coveredDestinationItems, [70])
    }

    func testLockedUnpreparedAndUnmappedRepresentationsAreFallback() {
        let representations = [
            PlayerBrowserGridSourceRepresentation(id: 1, sourceItem: 10),
            PlayerBrowserGridSourceRepresentation(id: 2, sourceItem: 20),
            PlayerBrowserGridSourceRepresentation(id: 3, sourceItem: 30),
            PlayerBrowserGridSourceRepresentation(id: 4, sourceItem: 40),
        ]
        let plan = PlayerBrowserGridSourceCoveragePlan(
            representations: representations,
            destinationBySource: [10: 100, 20: 200, 30: 300],
            preparedRepresentationIDs: [1, 3, 4],
            lockedFallbackIDs: [3]
        )

        XCTAssertEqual(plan.readyDestinationByRepresentation, [1: 100])
        XCTAssertEqual(plan.fallbackRepresentationIDs, [2, 3, 4])
        XCTAssertEqual(plan.coveredDestinationItems, [100])
    }

    func testMissingMappingCanBecomeReadyInANewPlan() {
        let representations = [
            PlayerBrowserGridSourceRepresentation(id: 1, sourceItem: 7),
        ]
        let missingPlan = PlayerBrowserGridSourceCoveragePlan(
            representations: representations,
            destinationBySource: [:],
            preparedRepresentationIDs: [1]
        )

        let mappedPlan = PlayerBrowserGridSourceCoveragePlan(
            representations: representations,
            destinationBySource: [7: 70],
            preparedRepresentationIDs: [1]
        )

        XCTAssertTrue(missingPlan.readyDestinationByRepresentation.isEmpty)
        XCTAssertEqual(missingPlan.fallbackRepresentationIDs, [1])
        XCTAssertTrue(missingPlan.coveredDestinationItems.isEmpty)
        XCTAssertEqual(mappedPlan.readyDestinationByRepresentation, [1: 70])
        XCTAssertTrue(mappedPlan.fallbackRepresentationIDs.isEmpty)
        XCTAssertEqual(mappedPlan.coveredDestinationItems, [70])
    }

    func testSelectionDemotionMovesPreparedRepresentationToFallback() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: .init(itemCount: 10, uniformImageSize: CGSize(width: 1, height: 1), columnCount: 3)
        ))
        let geometry = MobilePlayerBrowserVisualLayoutGeometry(layout: layout, mirrorsHorizontally: false)
        let initial = PlayerBrowserGridDestinationPlan(
            source: geometry, destination: geometry, latticeMap: .identity,
            selection: .init(visible: [7], anchor: 7)
        )
        let moved = try XCTUnwrap(initial.update(for: .init(visible: [8], anchor: 8)))
        let representations = [
            PlayerBrowserGridSourceRepresentation(id: 1, sourceItem: 7),
            PlayerBrowserGridSourceRepresentation(id: 2, sourceItem: 8),
        ]
        let readyPlan = PlayerBrowserGridSourceCoveragePlan(
            representations: representations,
            destinationBySource: initial.destinationBySource,
            preparedRepresentationIDs: [1, 2]
        )
        let demotedPlan = PlayerBrowserGridSourceCoveragePlan(
            representations: representations,
            destinationBySource: moved.plan.destinationBySource,
            preparedRepresentationIDs: [1, 2]
        )

        XCTAssertEqual(readyPlan.readyDestinationByRepresentation, [1: 7])
        XCTAssertEqual(readyPlan.coveredDestinationItems, [7])
        XCTAssertEqual(readyPlan.fallbackRepresentationIDs, [2])
        XCTAssertEqual(demotedPlan.readyDestinationByRepresentation, [2: 8])
        XCTAssertEqual(demotedPlan.fallbackRepresentationIDs, [1])
        XCTAssertEqual(demotedPlan.coveredDestinationItems, [8])
    }
}
