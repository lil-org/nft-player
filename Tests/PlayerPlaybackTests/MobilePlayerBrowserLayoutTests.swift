// ∅ 2026 lil org

import CoreGraphics
import XCTest
import PlayerCatalog
@testable import PlayerPlayback

final class MobilePlayerBrowserLayoutTests: XCTestCase {

    func testCatalogAspectRatiosMatchRowGeometryWithoutExpandingTheProfile() throws {
        let ratios = (1...23).map { AspectRatio(width: 7, height: $0 % 5 + 1) }
        for columns in [1, 2, 3, 5, 9] {
            let catalog = MobilePlayerBrowserAspectProfile(
                itemCount: ratios.count, aspectRatioProfile: .variable(ratios), columnCount: columns
            )
            let reference = MobilePlayerBrowserAspectProfile(itemImageSizes: ratios.map(\.size), columnCount: columns)
            for width: CGFloat in [240, 920] {
                func layout(_ profile: MobilePlayerBrowserAspectProfile) throws -> MobilePlayerBrowserLayout {
                    try XCTUnwrap(MobilePlayerBrowserLayout(
                        viewportSize: CGSize(width: width, height: 600),
                        minimumFirstRowCenterY: 44, aspectProfile: profile
                    ))
                }
                let actual = try layout(catalog)
                let expected = try layout(reference)
                XCTAssertEqual(actual.contentSize, expected.contentSize)
                XCTAssertEqual(actual.columnCount, expected.columnCount)
                XCTAssertEqual(actual.prefetchStride, expected.prefetchStride)
                for index in ratios.indices {
                    XCTAssertEqual(actual.itemFrame(at: index), expected.itemFrame(at: index))
                }
            }
        }
    }

    func testSharedLayoutDefaultRemainsThreeColumns() {
        XCTAssertEqual(MobilePlayerBrowserLayout.defaultColumnCount, 3)
    }

    func testDesktopFirstRowClearsToolbarWithoutReservingAHeader() throws {
        let size = CGSize(width: 320, height: 280)
        for imageSize in [CGSize(width: 325, height: 138), CGSize(width: 650, height: 163)] {
            let profile = MobilePlayerBrowserAspectProfile(
                itemCount: 30, uniformImageSize: imageSize, columnCount: 2
            )
            let layout = try XCTUnwrap(MobilePlayerBrowserLayout.viewportTransition(
                previousViewportSize: .zero,
                viewportSize: size,
                needsGeometryRefresh: false,
                displayScale: 2,
                minimumFirstRowCenterY: MobilePlayerBrowserLayout.desktopMinimumFirstRowCenterY,
                aspectProfile: profile,
                forcedTokenIndex: nil,
                focusedTokenIndex: nil
            ).layout)
            let first = try XCTUnwrap(layout.itemFrame(at: 0))
            XCTAssertGreaterThan(first.midY, 40)
            XCTAssertLessThan(first.minY, 4)
            XCTAssertEqual(first.width, size.width)
            XCTAssertEqual(first.height, first.width * imageSize.height / imageSize.width, accuracy: 0.001)

            let original = try XCTUnwrap(MobilePlayerBrowserLayout(viewportSize: size, aspectProfile: profile))
            XCTAssertEqual(original.columnCount, 4)
        }
    }

    func testDesktopLayoutRetainsDenseRowsWhenSpaceAllows() throws {
        let profile = MobilePlayerBrowserAspectProfile(
            heightToWidthRatios: [0.6, 0.5, 0.55, 0.6, 1, 2],
            columnCount: 2
        )
        for (width, columns) in [(320, 2), (777, 4)] {
            let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
                viewportSize: CGSize(width: width, height: 280),
                displayScale: 2,
                minimumFirstRowCenterY: MobilePlayerBrowserLayout.desktopMinimumFirstRowCenterY,
                aspectProfile: profile
            ))
            let first = try XCTUnwrap(layout.itemFrame(at: 0))
            let last = try XCTUnwrap(layout.itemFrame(at: 5))
            XCTAssertEqual(layout.columnCount, columns)
            XCTAssertEqual(first.minY, 0)
            XCTAssertGreaterThan(first.midY, 40)
            XCTAssertEqual(last.height, 2 * first.width)
            XCTAssertEqual(last.maxY, layout.contentSize.height, accuracy: 0.001)
        }
    }

    func testVisibleBoundsAndColumnsMatchFrameIntersections() throws {
        for columns in [1, 3, 5, 9, 18] {
            for variable in [false, true] {
                let ratios: [CGFloat] = (0..<103).map { variable && $0.isMultiple(of: 11) ? 1.8 : 0.7 }
                let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
                    viewportSize: CGSize(width: 390, height: 844),
                    topContentInset: 14,
                    aspectProfile: .init(heightToWidthRatios: ratios, columnCount: columns)
                ))
                let first = try XCTUnwrap(layout.itemFrame(at: 0))
                let last = try XCTUnwrap(layout.itemFrame(at: 102))
                let rects = [
                    first, last, first.union(last),
                    CGRect(x: 51, y: 92, width: 167, height: 435),
                    CGRect(x: -160, y: -230, width: 700, height: 940),
                    CGRect(x: 300, y: last.minY - 85, width: 160, height: 160),
                    CGRect(x: 395, y: 30, width: 100, height: 500),
                    CGRect(x: first.maxX + 0.1, y: 0, width: 0.5, height: 1000),
                    CGRect(x: 0, y: first.maxY + 0.1, width: 390, height: 0.5),
                    CGRect(x: 0, y: last.maxY + 1, width: 390, height: 400)
                ]
                for mirrored in [false, true] {
                    let geometry = MobilePlayerBrowserVisualLayoutGeometry(layout: layout, mirrorsHorizontally: mirrored)
                    for rect in rects {
                        var modelRect = rect
                        if mirrored { modelRect.origin.x = layout.contentSize.width - rect.maxX }
                        let expected = layout.candidateItemIndices(intersecting: modelRect).filter {
                            layout.itemFrame(at: $0)?.intersects(modelRect) == true
                        }
                        let visible = geometry.visibleItems(in: rect)
                        XCTAssertEqual(visible?.bounds.lowerBound, expected.first)
                        XCTAssertEqual(visible?.bounds.upperBound, expected.last)
                        XCTAssertEqual((0..<layout.itemCount).filter { visible?.contains($0) == true }, expected)
                    }
                }
            }
        }
    }

    func testItemSpacingHasIntegralDevicePixelLength() throws {
        for (displayScale, expectedSpacing) in [
            (CGFloat(1), CGFloat(2)),
            (CGFloat(2), CGFloat(1.5)),
            (CGFloat(3), CGFloat(5.0 / 3.0)),
        ] {
            let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
                viewportSize: CGSize(width: 390, height: 844),
                displayScale: displayScale,
                aspectProfile: MobilePlayerBrowserAspectProfile(
                    itemCount: 12,
                    uniformImageSize: CGSize(width: 1, height: 1)
                )
            ))

            XCTAssertEqual(
                layout.interItemSpacing,
                expectedSpacing,
                accuracy: 0.000_001
            )
            XCTAssertEqual(
                layout.interItemSpacing * displayScale,
                (layout.interItemSpacing * displayScale).rounded(),
                accuracy: 0.000_001
            )
        }
    }

    func testFractionalPixelCellWidthsKeepUniformPitchAndFillViewport() throws {
        let displayScale = CGFloat(2)
        let viewportSize = CGSize(width: 390, height: 844)
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            displayScale: displayScale,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 10,
                uniformImageSize: CGSize(width: 1, height: 1),
                columnCount: 5
            )
        ))
        let frames = try (0..<layout.columnCount).map {
            try XCTUnwrap(layout.itemFrame(at: $0))
        }
        let firstFrame = try XCTUnwrap(frames.first)
        let lastFrame = try XCTUnwrap(frames.last)
        let pitch = layout.itemWidth + layout.interItemSpacing

        XCTAssertNotEqual(
            layout.itemWidth * displayScale,
            (layout.itemWidth * displayScale).rounded()
        )
        for column in 1..<frames.count {
            XCTAssertEqual(
                frames[column].minX - frames[column - 1].minX,
                pitch,
                accuracy: 0.000_001
            )
            XCTAssertEqual(
                frames[column].minX - frames[column - 1].maxX,
                layout.interItemSpacing,
                accuracy: 0.000_001
            )
        }
        XCTAssertEqual(firstFrame.minX, 0)
        XCTAssertEqual(
            lastFrame.maxX,
            viewportSize.width,
            accuracy: 0.000_001
        )
    }

    func testVisualGeometryMirrorsFramesAndLookupForEveryGridMode() throws {
        let viewportSize = CGSize(width: 390, height: 844)
        for mode in MobileCollectionBrowserGridMode.allCases {
            let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
                viewportSize: viewportSize,
                aspectProfile: MobilePlayerBrowserAspectProfile(
                    itemCount: 40,
                    uniformImageSize: CGSize(width: 1, height: 1),
                    columnCount: mode.columnCount
                )
            ))
            let geometry = MobilePlayerBrowserVisualLayoutGeometry(
                layout: layout,
                mirrorsHorizontally: true
            )

            for itemIndex in 0..<layout.columnCount {
                let modelFrame = try XCTUnwrap(
                    layout.itemFrame(at: itemIndex)
                )
                let visualFrame = try XCTUnwrap(
                    geometry.itemFrame(at: itemIndex)
                )
                XCTAssertEqual(
                    visualFrame.minX,
                    layout.contentSize.width - modelFrame.maxX,
                    accuracy: 0.000_001
                )
                XCTAssertEqual(
                    geometry.itemIndex(at: CGPoint(
                        x: visualFrame.midX,
                        y: visualFrame.midY
                    )),
                    itemIndex
                )
                XCTAssertEqual(
                    geometry.nearestItemIndex(
                        to: CGPoint(
                            x: visualFrame.maxX + 0.25,
                            y: visualFrame.midY
                        ),
                        tolerance: 1
                    ),
                    itemIndex
                )
            }
        }
    }

    func testAllGridModesBuildBoundedVariableGeometryForTenThousandItems() throws {
        let itemCount = 10_000
        let ratios = (0..<itemCount).map {
            CGFloat(($0 * 37) % 113 + 50) / 100
        }
        let viewportSizes = [
            CGSize(width: 390, height: 844),
            CGSize(width: 844, height: 390),
        ]

        for viewportSize in viewportSizes {
            let columnMultiplier = viewportSize.width > viewportSize.height
                ? 2
                : 1
            for mode in MobileCollectionBrowserGridMode.allCases {
                let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
                    viewportSize: viewportSize,
                    topContentInset: 47,
                    bottomContentInset: 34,
                    aspectProfile: MobilePlayerBrowserAspectProfile(
                        heightToWidthRatios: ratios,
                        columnCount: mode.columnCount
                    )
                ))
                let expectedColumnCount = mode.columnCount * columnMultiplier
                let expectedRowCount = (itemCount - 1)
                    / expectedColumnCount + 1
                let firstFrame = try XCTUnwrap(layout.itemFrame(at: 0))
                let lastFrame = try XCTUnwrap(
                    layout.itemFrame(at: itemCount - 1)
                )

                XCTAssertEqual(layout.itemCount, itemCount)
                XCTAssertEqual(layout.columnCount, expectedColumnCount)
                XCTAssertEqual(layout.rowCount, expectedRowCount)
                XCTAssertEqual(layout.cachedVariableRowCount, expectedRowCount)
                XCTAssertTrue(layout.contentSize.width.isFinite)
                XCTAssertTrue(layout.contentSize.height.isFinite)
                XCTAssertGreaterThan(layout.contentSize.height, 0)
                XCTAssertTrue(firstFrame.minX.isFinite)
                XCTAssertTrue(firstFrame.minY.isFinite)
                XCTAssertTrue(lastFrame.maxX.isFinite)
                XCTAssertTrue(lastFrame.maxY.isFinite)
            }
        }
    }

    func testBustaBouncaUsesFullWidthAndWidthDerivedRowHeight() throws {
        let viewportWidth: CGFloat = 430
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: viewportWidth, height: 932),
            topContentInset: 59,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 12,
                uniformImageSize: CGSize(width: 210, height: 373)
            )
        ))
        let itemSize = try XCTUnwrap(layout.uniformItemSize)

        XCTAssertEqual(layout.columnCount, MobilePlayerBrowserLayout.defaultColumnCount)
        XCTAssertEqual(
            itemSize.width * 3 + MobilePlayerBrowserLayout.itemSpacing * 2,
            viewportWidth,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            itemSize.height,
            itemSize.width * 373 / 210,
            accuracy: 0.000_001
        )
        XCTAssertEqual(layout.visibleRowCount, 4)
        XCTAssertEqual(layout.prefetchStride, 12)
    }

    func testSquareArtRemainsThreeWideAndPrefetchIsCapped() throws {
        let viewportWidth: CGFloat = 390
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: viewportWidth, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 30,
                uniformImageSize: CGSize(width: 512, height: 512)
            )
        ))
        let itemSize = try XCTUnwrap(layout.uniformItemSize)

        XCTAssertEqual(
            itemSize.width * 3 + MobilePlayerBrowserLayout.itemSpacing * 2,
            viewportWidth,
            accuracy: 0.000_001
        )
        XCTAssertEqual(itemSize.height, itemSize.width, accuracy: 0.000_001)
        XCTAssertEqual(layout.visibleRowCount, 6)
        XCTAssertEqual(
            layout.prefetchStride,
            MobilePlayerBrowserLayout.preferredPrefetchRowCount * 3,
            "the row lookahead binds before the six visible rows do"
        )
    }

    func testDensePortraitGridUsesPreferredRowsWithinTheItemCeiling() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 500,
                uniformImageSize: CGSize(width: 512, height: 512),
                columnCount: 5
            )
        ))
        XCTAssertEqual(layout.columnCount, 5)
        XCTAssertGreaterThan(
            layout.visibleRowCount,
            MobilePlayerBrowserLayout.preferredPrefetchRowCount
        )
        XCTAssertEqual(
            layout.prefetchStride,
            MobilePlayerBrowserLayout.preferredPrefetchRowCount * 5
        )
        XCTAssertGreaterThan(
            layout.prefetchStride,
            ((MobilePlayerBrowserLayout.prefetchItemBudget - 1) / 5 + 1) * 5,
            "the item budget on its own would lead by only three rows here"
        )
    }

    func testDenseLandscapePrefetchCapPreservesDecodedFiveRowCoverage() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 844, height: 390),
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 500,
                uniformImageSize: CGSize(width: 512, height: 512),
                columnCount: 5
            )
        ))
        XCTAssertEqual(layout.columnCount, 10)
        XCTAssertEqual(
            layout.prefetchStride,
            MobilePlayerBrowserLayout.maximumPrefetchStride
        )

        let decodedRadii = PlayerCollectionBrowseMediaWindowPolicy.decodedRadii(
            prefetchStride: layout.prefetchStride
        )
        XCTAssertEqual(decodedRadii.preferred, 50)
        XCTAssertEqual(decodedRadii.opposite, 25)
        XCTAssertEqual(
            decodedRadii.preferred / layout.columnCount,
            MobilePlayerBrowserLayout.preferredPrefetchRowCount,
            "two capped strides still keep five complete landscape rows decoded ahead"
        )
        let fileRadii = PlayerCollectionBrowseMediaWindowPolicy.fileRadii(
            prefetchStride: layout.prefetchStride
        )
        XCTAssertEqual(fileRadii.preferred, 150)
        XCTAssertEqual(fileRadii.opposite, 50)
    }

    func testCompactCoverageAlignsSuppliedProjectedRangesToFullRows() throws {
        XCTAssertEqual(
            PlayerCollectionBrowseMediaWindowPolicy.rowAlignedRefreshDistance(
                prefetchStride: 25,
                columnCount: 5
            ),
            25
        )
        let landscapeRefreshDistance = PlayerCollectionBrowseMediaWindowPolicy
            .rowAlignedRefreshDistance(
                prefetchStride: 25,
                columnCount: 10
            )
        XCTAssertEqual(landscapeRefreshDistance, 30)
        XCTAssertFalse(
            PlayerCollectionBrowseMediaWindowPolicy.shouldRefresh(
                previousTokenIndex: 50,
                nextTokenIndex: 79,
                refreshDistance: landscapeRefreshDistance,
                force: false
            )
        )
        XCTAssertTrue(
            PlayerCollectionBrowseMediaWindowPolicy.shouldRefresh(
                previousTokenIndex: 50,
                nextTokenIndex: 80,
                refreshDistance: landscapeRefreshDistance,
                force: false
            )
        )

        let portrait = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: 50,
                requiredTokenRange: 37...83,
                itemCount: 200,
                columnCount: 5,
                prefetchStride: 25,
                prefersIncreasingIndices: true
            )
        )
        XCTAssertEqual(portrait.decodedRange, 35...84)

        let landscape = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: 54,
                requiredTokenRange: 30...109,
                itemCount: 200,
                columnCount: 10,
                prefetchStride: 25,
                prefersIncreasingIndices: true
            )
        )
        XCTAssertEqual(landscape.decodedRange, 30...109)
        XCTAssertTrue((50...99).allSatisfy(landscape.decodedRange.contains))
    }

    func testCompactCoverageMirrorsDirectionAndUnionsFileRange() throws {
        let increasing = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: 499,
                requiredTokenRange: 445...499,
                itemCount: 500,
                columnCount: 5,
                prefetchStride: 25,
                prefersIncreasingIndices: true
            )
        )
        XCTAssertEqual(increasing.decodedRange, 445...499)
        XCTAssertEqual(increasing.fileRange, 445...499)

        let decreasing = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: 50,
                requiredTokenRange: 12...58,
                itemCount: 200,
                columnCount: 5,
                prefetchStride: 25,
                prefersIncreasingIndices: false
            )
        )
        XCTAssertEqual(decreasing.decodedRange, 10...59)
        XCTAssertEqual(decreasing.fileRange, 0...100)
        XCTAssertTrue(
            decreasing.decodedRange.allSatisfy(decreasing.fileRange.contains)
        )
    }

    func testCompactCoverageClampsToPartialCollectionRows() throws {
        let increasing = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: 99,
                requiredTokenRange: 90...102,
                itemCount: 103,
                columnCount: 10,
                prefetchStride: 25,
                prefersIncreasingIndices: true
            )
        )
        XCTAssertEqual(increasing.decodedRange, 90...102)

        let decreasing = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: 99,
                requiredTokenRange: 60...102,
                itemCount: 103,
                columnCount: 10,
                prefetchStride: 25,
                prefersIncreasingIndices: false
            )
        )
        XCTAssertEqual(decreasing.decodedRange, 60...102)
    }

    func testCompactCoverageRejectsInvalidGeometry() {
        let cases = [
            (center: 9, required: 10...20, itemCount: 100, columns: 5),
            (center: 21, required: 10...20, itemCount: 100, columns: 5),
            (center: -1, required: -2 ... -1, itemCount: 100, columns: 5),
            (center: 10, required: 10...100, itemCount: 100, columns: 5),
            (center: 10, required: 10...20, itemCount: 100, columns: 0),
        ]

        for testCase in cases {
            XCTAssertNil(
                PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                    centeredAt: testCase.center,
                    requiredTokenRange: testCase.required,
                    itemCount: testCase.itemCount,
                    columnCount: testCase.columns,
                    prefetchStride: 25,
                    prefersIncreasingIndices: true
                )
            )
        }
    }

    func testCompactCoverageUsesProjectedVariableRowVisibility() throws {
        let viewportSize = CGSize(width: 390, height: 844)
        let columnCount = 5
        let itemCount = 500
        let itemWidth = try XCTUnwrap(MobilePlayerBrowserLayout.itemWidth(
            viewportSize: viewportSize,
            columnCount: columnCount
        ))
        let heightToWidthRatios =
            Array(repeating: CGFloat(800) / itemWidth, count: columnCount)
            + Array(
                repeating: CGFloat(20) / itemWidth,
                count: itemCount - columnCount
            )
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            topContentInset: 59,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                heightToWidthRatios: heightToWidthRatios,
                columnCount: columnCount
            )
        ))

        func visibleTokenRange(at offsetY: CGFloat) throws -> ClosedRange<Int> {
            let viewport = CGRect(
                x: 0,
                y: offsetY,
                width: viewportSize.width,
                height: viewportSize.height
            )
            let visibleIndices = (0..<itemCount).filter { tokenIndex in
                layout.itemFrame(at: tokenIndex)?.intersects(viewport) == true
            }
            let first = try XCTUnwrap(visibleIndices.first)
            let last = try XCTUnwrap(visibleIndices.last)
            return first...last
        }

        let currentAnchor = 2
        let currentOffsetY = try XCTUnwrap(
            layout.itemFrame(at: currentAnchor)
        ).midY - viewportSize.height / 2
        let refreshDistance = PlayerCollectionBrowseMediaWindowPolicy
            .rowAlignedRefreshDistance(
                prefetchStride: layout.prefetchStride,
                columnCount: columnCount
            )
        let projectedAnchor = currentAnchor + refreshDistance
        let projectedOffsetY = try XCTUnwrap(
            layout.itemFrame(at: projectedAnchor)
        ).midY - viewportSize.height / 2
        let currentRange = try visibleTokenRange(at: currentOffsetY)
        let projectedRange = try visibleTokenRange(at: projectedOffsetY)
        let requiredRange = min(
            currentRange.lowerBound,
            projectedRange.lowerBound
        )...max(
            currentRange.upperBound,
            projectedRange.upperBound
        )

        XCTAssertEqual(layout.prefetchStride, 25)
        XCTAssertEqual(currentOffsetY, 37, accuracy: 0.000_001)
        XCTAssertEqual(currentRange, 0...9)
        XCTAssertEqual(projectedRange, 0...124)
        XCTAssertEqual(requiredRange, 0...124)

        let coverage = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: currentAnchor,
                requiredTokenRange: requiredRange,
                itemCount: itemCount,
                columnCount: columnCount,
                prefetchStride: layout.prefetchStride,
                prefersIncreasingIndices: true
            )
        )
        XCTAssertEqual(coverage.decodedRange, 0...124)
        XCTAssertTrue(coverage.decodedRange.contains(35))
        XCTAssertTrue(
            coverage.decodedRange.allSatisfy(coverage.fileRange.contains)
        )
    }

    func testNearestFirstTokenIndicesMirrorDirection() {
        let increasing = PlayerCollectionBrowseMediaWindowPolicy
            .nearestFirstTokenIndices(
                centeredAt: 5,
                in: 2...8,
                prefersIncreasingIndices: true
            )
        let decreasing = PlayerCollectionBrowseMediaWindowPolicy
            .nearestFirstTokenIndices(
                centeredAt: 5,
                in: 2...8,
                prefersIncreasingIndices: false
            )

        XCTAssertEqual(increasing, [5, 6, 4, 7, 3, 8, 2])
        XCTAssertEqual(decreasing, [5, 4, 6, 3, 7, 2, 8])
    }

    func testCompactCoverageHandlesExtremeCollectionBounds() throws {
        let lastTokenIndex = Int.max - 1
        let coverage = try XCTUnwrap(
            PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
                centeredAt: lastTokenIndex - 4,
                requiredTokenRange: (lastTokenIndex - 9)...lastTokenIndex,
                itemCount: Int.max,
                columnCount: 10,
                prefetchStride: Int.max,
                prefersIncreasingIndices: true
            )
        )
        XCTAssertEqual(coverage.decodedRange.upperBound, lastTokenIndex)
        XCTAssertTrue(coverage.decodedRange.contains(lastTokenIndex - 4))
        XCTAssertTrue(
            coverage.decodedRange.allSatisfy(coverage.fileRange.contains)
        )

        XCTAssertEqual(
            PlayerCollectionBrowseMediaWindowPolicy.nearestFirstTokenIndices(
                centeredAt: Int.max - 2,
                in: (Int.max - 4)...(Int.max - 1),
                prefersIncreasingIndices: true
            ),
            [Int.max - 2, Int.max - 1, Int.max - 3, Int.max - 4]
        )
    }

    func testMixedAspectItemsUseTallestAspectOnlyWithinTheirRow() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(itemImageSizes: [
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 1, height: 2),
                CGSize(width: 2, height: 1),
                CGSize(width: 2, height: 1),
                CGSize(width: 2, height: 1),
            ])
        ))

        XCTAssertFalse(layout.usesUniformRowHeights)
        XCTAssertEqual(layout.cachedVariableRowCount, 2)
        for itemIndex in 0...2 {
            XCTAssertEqual(
                try XCTUnwrap(layout.itemSize(at: itemIndex)).height,
                layout.itemWidth * 2,
                accuracy: 0.000_001
            )
        }
        for itemIndex in 3...5 {
            XCTAssertEqual(
                try XCTUnwrap(layout.itemSize(at: itemIndex)).height,
                layout.itemWidth * 0.5,
                accuracy: 0.000_001
            )
        }
    }

    func testInYourDreamsUsesVariableCachedRowHeights() throws {
        let wideLandscapeSize = CGSize(width: 325, height: 183)
        let portraitSize = CGSize(width: 140, height: 249)
        let landscapeSize = CGSize(width: 325, height: 244)
        let tokenImageSizes: [Int: CGSize] = [
            2: landscapeSize, 4: portraitSize, 5: portraitSize,
            6: portraitSize, 7: landscapeSize, 8: wideLandscapeSize,
            12: wideLandscapeSize, 13: landscapeSize, 14: wideLandscapeSize,
            15: wideLandscapeSize, 16: landscapeSize, 17: landscapeSize,
            19: wideLandscapeSize, 20: portraitSize, 22: wideLandscapeSize,
            23: wideLandscapeSize, 24: wideLandscapeSize, 25: wideLandscapeSize,
            26: wideLandscapeSize, 27: wideLandscapeSize, 34: wideLandscapeSize,
            35: portraitSize, 36: wideLandscapeSize, 40: wideLandscapeSize,
            42: wideLandscapeSize, 43: wideLandscapeSize, 45: landscapeSize,
            46: portraitSize, 49: portraitSize, 51: wideLandscapeSize,
            52: wideLandscapeSize, 63: portraitSize, 64: wideLandscapeSize,
            65: portraitSize, 66: portraitSize, 67: portraitSize,
            68: portraitSize, 69: portraitSize, 70: wideLandscapeSize,
            71: portraitSize, 72: portraitSize, 73: portraitSize,
            74: wideLandscapeSize, 75: portraitSize,
        ]
        var itemImageSizes = Array(repeating: CGSize(width: 1, height: 1), count: 76)
        for (itemIndex, imageSize) in tokenImageSizes {
            itemImageSizes[itemIndex] = imageSize
        }
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 430, height: 932),
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemImageSizes: itemImageSizes
            )
        ))
        let expectedRowRatios: [CGFloat] = [
            1,
            249 / 140,
            249 / 140,
            1,
            244 / 325,
            244 / 325,
            249 / 140,
            1,
            183 / 325,
            1,
            1,
            249 / 140,
            1,
            1,
            1,
            249 / 140,
            249 / 140,
            1,
            1,
            1,
            1,
            249 / 140,
            249 / 140,
            249 / 140,
            249 / 140,
            249 / 140,
        ]

        XCTAssertEqual(layout.cachedVariableRowCount, expectedRowRatios.count)
        for (rowIndex, expectedRatio) in expectedRowRatios.enumerated() {
            XCTAssertEqual(
                try XCTUnwrap(
                    layout.itemSize(at: rowIndex * layout.columnCount)
                ).height,
                layout.itemWidth * expectedRatio,
                accuracy: 0.000_001
            )
        }
        XCTAssertEqual(
            layout.contentSize.height,
            expectedRowRatios.reduce(0, +) * layout.itemWidth
                + CGFloat(expectedRowRatios.count - 1)
                    * MobilePlayerBrowserLayout.itemSpacing,
            accuracy: 0.000_001
        )
    }

    func testUniformAspectItemsUseFixedSizeFastPath() throws {
        XCTAssertTrue(MobilePlayerBrowserAspectProfile(itemImageSizes: [
            CGSize(width: 512, height: 512),
            CGSize(width: 1, height: 1),
            CGSize(width: 2048, height: 2048),
        ]).usesUniformAspectRatio)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 10_000,
            uniformImageSize: CGSize(width: 512, height: 512)
        )
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: aspectProfile
        ))

        XCTAssertTrue(aspectProfile.usesUniformAspectRatio)
        XCTAssertTrue(layout.usesUniformRowHeights)
        XCTAssertEqual(layout.cachedVariableRowCount, 0)
        XCTAssertNotNil(layout.uniformItemSize)
        XCTAssertEqual(layout.itemSize(at: 0), layout.itemSize(at: 9_999))
        XCTAssertEqual(layout.rowCount, 3_334)
        let finalItemFrame = try XCTUnwrap(layout.itemFrame(at: 9_999))
        XCTAssertEqual(
            finalItemFrame.maxY + 34,
            layout.contentSize.height,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            visibleItemIndices(inInteriorOf: finalItemFrame, layout: layout),
            [9_999]
        )
    }

    func testUniformVisibleLookupSafelyHandlesExtremeFiniteRectangles() throws {
        let itemCount = 12
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: itemCount,
                uniformImageSize: CGSize(width: 1, height: 1)
            )
        ))
        let extremeCoordinate = CGFloat.greatestFiniteMagnitude / 4

        XCTAssertEqual(
            layout.candidateItemIndices(intersecting: CGRect(
                x: 0,
                y: -extremeCoordinate,
                width: layout.contentSize.width,
                height: 1
            )),
            0..<0
        )
        XCTAssertEqual(
            layout.candidateItemIndices(intersecting: CGRect(
                x: 0,
                y: extremeCoordinate,
                width: layout.contentSize.width,
                height: 1
            )),
            0..<0
        )
        XCTAssertEqual(
            layout.candidateItemIndices(intersecting: CGRect(
                x: 0,
                y: -extremeCoordinate,
                width: layout.contentSize.width,
                height: extremeCoordinate * 2
            )),
            0..<itemCount
        )
    }

    func testUniformVisibleLookupKeepsExtremeItemCountArithmeticBounded() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: Int.max,
                uniformImageSize: CGSize(width: 1, height: 1)
            )
        ))
        let extremeCoordinate = CGFloat.greatestFiniteMagnitude / 4
        let candidates = layout.candidateItemIndices(intersecting: CGRect(
            x: 0,
            y: -extremeCoordinate,
            width: layout.contentSize.width,
            height: extremeCoordinate * 2
        ))

        XCTAssertEqual(candidates.lowerBound, 0)
        XCTAssertEqual(candidates.upperBound, Int.max)
    }

    func testPartialFinalRowUsesOnlyItsExistingItems() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: MobilePlayerBrowserAspectProfile(itemImageSizes: [
                CGSize(width: 1, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 2, height: 1),
            ])
        ))

        XCTAssertEqual(
            try XCTUnwrap(layout.itemSize(at: 0)).height,
            layout.itemWidth,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(layout.itemSize(at: 3)).height,
            layout.itemWidth * 0.5,
            accuracy: 0.000_001
        )
    }

    func testInvalidAspectMetadataPreservesItemPositionsAndFallsBackToSquare() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: MobilePlayerBrowserAspectProfile(itemImageSizes: [
                CGSize(width: 2, height: 1),
                .zero,
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 2),
            ])
        ))

        XCTAssertEqual(
            try XCTUnwrap(layout.itemSize(at: 0)).height,
            layout.itemWidth,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(layout.itemSize(at: 3)).height,
            layout.itemWidth * 2,
            accuracy: 0.000_001
        )
    }

    func testVariableFramesPackRowsAndVisibleLookupDoesNotSkipItems() throws {
        let topInset: CGFloat = 10
        let bottomInset: CGFloat = 20
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: topInset,
            bottomContentInset: bottomInset,
            aspectProfile: MobilePlayerBrowserAspectProfile(itemImageSizes: [
                CGSize(width: 1, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 2, height: 1),
                CGSize(width: 2, height: 1),
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 2),
            ])
        ))
        let firstRowFrame = try XCTUnwrap(layout.itemFrame(at: 0))
        let secondRowFrame = try XCTUnwrap(layout.itemFrame(at: 3))
        let finalRowFrame = try XCTUnwrap(layout.itemFrame(at: 6))

        XCTAssertEqual(firstRowFrame.minY, topInset, accuracy: 0.000_001)
        XCTAssertEqual(
            secondRowFrame.minY,
            firstRowFrame.maxY + MobilePlayerBrowserLayout.itemSpacing,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            finalRowFrame.minY,
            secondRowFrame.maxY + MobilePlayerBrowserLayout.itemSpacing,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(layout.itemFrame(at: 2)).maxX,
            layout.contentSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            layout.contentSize.height,
            finalRowFrame.maxY + bottomInset,
            accuracy: 0.000_001
        )

        XCTAssertEqual(
            visibleItemIndices(inInteriorOf: secondRowFrame, layout: layout),
            [3, 4, 5]
        )
    }

    func testRotationRecalculatesGeometryAndPrefetchStride() throws {
        let portraitViewportSize = CGSize(width: 430, height: 932)
        let landscapeViewportSize = CGSize(width: 932, height: 430)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 12,
            uniformImageSize: CGSize(width: 210, height: 373)
        )
        let portraitTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: .zero,
            viewportSize: portraitViewportSize,
            needsGeometryRefresh: true,
            topContentInset: 59,
            bottomContentInset: 34,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 7
        )
        let rotationTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: portraitViewportSize,
            viewportSize: landscapeViewportSize,
            needsGeometryRefresh: false,
            bottomContentInset: 21,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 7
        )
        let portrait = try XCTUnwrap(portraitTransition.layout)
        let landscape = try XCTUnwrap(rotationTransition.layout)
        let portraitItemSize = try XCTUnwrap(portrait.uniformItemSize)
        let landscapeItemSize = try XCTUnwrap(landscape.uniformItemSize)

        XCTAssertEqual(aspectProfile.columnCount, 3)
        XCTAssertEqual(portrait.columnCount, 3)
        XCTAssertEqual(landscape.columnCount, 6)
        XCTAssertEqual(portrait.rowCount, 4)
        XCTAssertEqual(landscape.rowCount, 2)
        XCTAssertNotEqual(portraitItemSize, landscapeItemSize)
        XCTAssertEqual(portrait.prefetchStride, 12)
        XCTAssertEqual(landscape.prefetchStride, 12)
        XCTAssertEqual(rotationTransition.retainedFocusTokenIndex, 7)
        XCTAssertLessThan(landscapeItemSize.height, landscapeViewportSize.height)
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 5)).maxX,
            landscapeViewportSize.width,
            accuracy: 0.000_001
        )

        let finalItemFrame = try XCTUnwrap(landscape.itemFrame(at: 11))
        let maximumContentOffsetY = max(
            landscape.contentSize.height - landscapeViewportSize.height,
            0
        )
        XCTAssertTrue(
            PlayerCollectionScrollPolicy.hasViewedToEnd(
                finalItemFrame: finalItemFrame,
                viewport: CGRect(
                    x: 0,
                    y: maximumContentOffsetY,
                    width: landscapeViewportSize.width,
                    height: landscapeViewportSize.height
                ),
                maximumContentOffsetY: maximumContentOffsetY,
                epsilon: 0.75
            )
        )
    }

    func testSafeAreaOnlyRelayoutPreservesInteriorRowsAndScrollBoundaries() throws {
        let viewportSize = CGSize(width: 430, height: 932)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 24,
            uniformImageSize: CGSize(width: 210, height: 373)
        )
        let hiddenStatusBarLayout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            topContentInset: 0,
            bottomContentInset: 34,
            aspectProfile: aspectProfile
        ))
        let visibleStatusBarLayout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            topContentInset: 59,
            bottomContentInset: 34,
            aspectProfile: aspectProfile
        ))
        let previousContentOffsetY: CGFloat = 320
        let topInsetDelta: CGFloat = 59
        let hiddenStatusBarRange: ClosedRange<CGFloat> = 0...max(
            hiddenStatusBarLayout.contentSize.height - viewportSize.height,
            0
        )
        let visibleStatusBarRange: ClosedRange<CGFloat> = 0...max(
            visibleStatusBarLayout.contentSize.height - viewportSize.height,
            0
        )
        let compensatedContentOffsetY =
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: previousContentOffsetY,
                previousRange: hiddenStatusBarRange,
                updatedRange: visibleStatusBarRange,
                topContentInsetDelta: topInsetDelta,
                boundaryEpsilon: 0.75
            )

        XCTAssertEqual(
            visibleStatusBarLayout.contentSize.height
                - hiddenStatusBarLayout.contentSize.height,
            topInsetDelta,
            accuracy: 0.000_001
        )
        for itemIndex in [0, 7, 23] {
            let hiddenFrame = try XCTUnwrap(
                hiddenStatusBarLayout.itemFrame(at: itemIndex)
            )
            let visibleFrame = try XCTUnwrap(
                visibleStatusBarLayout.itemFrame(at: itemIndex)
            )
            XCTAssertEqual(
                visibleFrame.minY - hiddenFrame.minY,
                topInsetDelta,
                accuracy: 0.000_001
            )
            XCTAssertEqual(visibleFrame.size, hiddenFrame.size)
            XCTAssertEqual(
                visibleFrame.midY - compensatedContentOffsetY,
                hiddenFrame.midY - previousContentOffsetY,
                accuracy: 0.000_001
            )
        }
        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: hiddenStatusBarRange.lowerBound,
                previousRange: hiddenStatusBarRange,
                updatedRange: visibleStatusBarRange,
                topContentInsetDelta: topInsetDelta,
                boundaryEpsilon: 0.75
            ),
            visibleStatusBarRange.lowerBound
        )
        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: hiddenStatusBarRange.upperBound,
                previousRange: hiddenStatusBarRange,
                updatedRange: visibleStatusBarRange,
                topContentInsetDelta: topInsetDelta,
                boundaryEpsilon: 0.75
            ),
            visibleStatusBarRange.upperBound
        )
        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: 0.5,
                previousRange: 0...0.5,
                updatedRange: 0...10,
                topContentInsetDelta: topInsetDelta,
                boundaryEpsilon: 0.75
            ),
            10
        )
        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: compensatedContentOffsetY,
                previousRange: visibleStatusBarRange,
                updatedRange: hiddenStatusBarRange,
                topContentInsetDelta: -topInsetDelta,
                boundaryEpsilon: 0.75
            ),
            previousContentOffsetY,
            accuracy: 0.000_001
        )
    }

    func testSafeAreaOffsetClampsFiniteAdditionOverflowTowardUpdatedBoundary() {
        let extreme = CGFloat.greatestFiniteMagnitude
        let interiorMagnitude = extreme * 0.75

        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: interiorMagnitude,
                previousRange: 0...extreme,
                updatedRange: 0...extreme,
                topContentInsetDelta: interiorMagnitude,
                boundaryEpsilon: 0
            ),
            extreme
        )
        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: -interiorMagnitude,
                previousRange: (-extreme)...0,
                updatedRange: (-extreme)...0,
                topContentInsetDelta: -interiorMagnitude,
                boundaryEpsilon: 0
            ),
            -extreme
        )
    }

    func testSafeAreaOffsetKeepsInteriorAndBottomStickyForBottomOnlyChange() {
        let previousRange: ClosedRange<CGFloat> = 0...100
        let updatedRange: ClosedRange<CGFloat> = 0...140

        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: 40,
                previousRange: previousRange,
                updatedRange: updatedRange,
                topContentInsetDelta: 0,
                boundaryEpsilon: 0.75
            ),
            40
        )
        XCTAssertEqual(
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: previousRange.upperBound,
                previousRange: previousRange,
                updatedRange: updatedRange,
                topContentInsetDelta: 0,
                boundaryEpsilon: 0.75
            ),
            updatedRange.upperBound
        )
    }

    func testInitialLandscapeLayoutDoublesBaseColumnCount() throws {
        let viewportSize = CGSize(width: 844, height: 390)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 7,
            uniformImageSize: CGSize(width: 1, height: 1)
        )
        let transition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: .zero,
            viewportSize: viewportSize,
            needsGeometryRefresh: false,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 4
        )
        let layout = try XCTUnwrap(transition.layout)

        XCTAssertTrue(transition.needsInitialLayout)
        XCTAssertEqual(aspectProfile.columnCount, 3)
        XCTAssertEqual(layout.columnCount, 6)
        XCTAssertEqual(layout.rowCount, 2)
        // Three visible rows at six columns, under the 25-item ceiling.
        XCTAssertEqual(layout.prefetchStride, 18)
        XCTAssertEqual(
            try XCTUnwrap(layout.itemFrame(at: 5)).maxX,
            viewportSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(layout.itemFrame(at: 6)).minX,
            0,
            accuracy: 0.000_001
        )
    }

    func testFiveColumnModeUsesFivePortraitAndTenLandscapeColumns() throws {
        let portraitSize = CGSize(width: 390, height: 844)
        let landscapeSize = CGSize(width: 844, height: 390)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 21,
            uniformImageSize: CGSize(width: 1, height: 1),
            columnCount: 5
        )
        let portrait = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: portraitSize,
            aspectProfile: aspectProfile
        ))
        let landscape = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: landscapeSize,
            aspectProfile: aspectProfile
        ))

        XCTAssertEqual(portrait.columnCount, 5)
        XCTAssertEqual(portrait.rowCount, 5)
        XCTAssertEqual(landscape.columnCount, 10)
        XCTAssertEqual(landscape.rowCount, 3)
        XCTAssertEqual(
            try XCTUnwrap(portrait.itemFrame(at: 4)).maxX,
            portraitSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 9)).maxX,
            landscapeSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 10)).minX,
            0,
            accuracy: 0.000_001
        )
    }

    func testNineColumnModeUsesNinePortraitAndEighteenLandscapeColumns() throws {
        let portraitSize = CGSize(width: 390, height: 844)
        let landscapeSize = CGSize(width: 844, height: 390)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 37,
            uniformImageSize: CGSize(width: 1, height: 1),
            columnCount: MobileCollectionBrowserGridMode.nineColumns.columnCount
        )
        let portrait = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: portraitSize,
            aspectProfile: aspectProfile
        ))
        let landscape = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: landscapeSize,
            aspectProfile: aspectProfile
        ))

        XCTAssertEqual(portrait.columnCount, 9)
        XCTAssertEqual(portrait.rowCount, 5)
        XCTAssertEqual(landscape.columnCount, 18)
        XCTAssertEqual(landscape.rowCount, 3)
        XCTAssertEqual(
            try XCTUnwrap(portrait.itemFrame(at: 8)).maxX,
            portraitSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 17)).maxX,
            landscapeSize.width,
            accuracy: 0.000_001
        )
    }

    func testSquareViewportKeepsPortraitColumnCount() throws {
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 8,
            uniformImageSize: CGSize(width: 1, height: 1),
            columnCount: 2
        )
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 430, height: 430),
            aspectProfile: aspectProfile
        ))

        XCTAssertEqual(aspectProfile.columnCount, 2)
        XCTAssertEqual(layout.columnCount, 2)
    }

    func testTwoColumnUniformGeometryUsesFullWidthAndFindsPartialFinalRow() throws {
        let viewportWidth: CGFloat = 390
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 5,
            uniformImageSize: CGSize(width: 1, height: 1),
            columnCount: 2
        )
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: viewportWidth, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: aspectProfile
        ))
        let itemSize = try XCTUnwrap(layout.uniformItemSize)
        let finalItemFrame = try XCTUnwrap(layout.itemFrame(at: 4))

        XCTAssertEqual(aspectProfile.columnCount, 2)
        XCTAssertEqual(layout.columnCount, 2)
        XCTAssertEqual(layout.rowCount, 3)
        XCTAssertEqual(
            itemSize.width * 2 + MobilePlayerBrowserLayout.itemSpacing,
            viewportWidth,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(layout.itemFrame(at: 1)).maxX,
            viewportWidth,
            accuracy: 0.000_001
        )
        XCTAssertEqual(finalItemFrame.minX, 0, accuracy: 0.000_001)
        XCTAssertEqual(layout.visibleRowCount, 4)
        XCTAssertEqual(layout.prefetchStride, 8)

        XCTAssertEqual(
            visibleItemIndices(inInteriorOf: finalItemFrame, layout: layout),
            [4]
        )
    }

    func testTwoColumnVariableRowsGroupPairsAndPackFrames() throws {
        let topInset: CGFloat = 10
        let bottomInset: CGFloat = 20
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: topInset,
            bottomContentInset: bottomInset,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemImageSizes: [
                    CGSize(width: 2, height: 1),
                    CGSize(width: 1, height: 1),
                    CGSize(width: 1, height: 2),
                    CGSize(width: 2, height: 1),
                    CGSize(width: 4, height: 1),
                ],
                columnCount: 2
            )
        ))
        let firstRowFrame = try XCTUnwrap(layout.itemFrame(at: 0))
        let secondRowFrame = try XCTUnwrap(layout.itemFrame(at: 2))
        let finalRowFrame = try XCTUnwrap(layout.itemFrame(at: 4))

        XCTAssertEqual(layout.columnCount, 2)
        XCTAssertEqual(layout.rowCount, 3)
        XCTAssertFalse(layout.usesUniformRowHeights)
        XCTAssertEqual(layout.cachedVariableRowCount, 3)
        XCTAssertEqual(firstRowFrame.height, layout.itemWidth, accuracy: 0.000_001)
        XCTAssertEqual(
            secondRowFrame.height,
            layout.itemWidth * 2,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            finalRowFrame.height,
            layout.itemWidth * 0.25,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            secondRowFrame.minY,
            firstRowFrame.maxY + MobilePlayerBrowserLayout.itemSpacing,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            finalRowFrame.minY,
            secondRowFrame.maxY + MobilePlayerBrowserLayout.itemSpacing,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(layout.itemFrame(at: 3)).maxX,
            layout.contentSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            layout.contentSize.height,
            finalRowFrame.maxY + bottomInset,
            accuracy: 0.000_001
        )

        XCTAssertEqual(
            visibleItemIndices(inInteriorOf: secondRowFrame, layout: layout),
            [2, 3]
        )
    }

    func testTwoColumnLandscapeVariableRowsMergeCachedPortraitRowPairs() throws {
        try assertLandscapeVariableRows(
            itemImageSizes: [
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 1, height: 2),
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 3),
            ],
            baseColumnCount: 2,
            expectedRowRatios: [2, 3]
        )
    }

    func testLandscapeVariableRowsMergePortraitRowsAndFindPartialFinalRow() throws {
        try assertLandscapeVariableRows(
            itemImageSizes: [
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 1),
                CGSize(width: 4, height: 3),
                CGSize(width: 1, height: 2),
                CGSize(width: 2, height: 1),
                CGSize(width: 2, height: 1),
                CGSize(width: 1, height: 3),
            ],
            baseColumnCount: MobilePlayerBrowserLayout.defaultColumnCount,
            expectedRowRatios: [2, 3]
        )
    }

    func testTwoColumnRotationDoublesColumnsAndRetainsFocus() throws {
        let portraitSize = CGSize(width: 430, height: 932)
        let landscapeSize = CGSize(width: 932, height: 430)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 12,
            uniformImageSize: CGSize(width: 210, height: 373),
            columnCount: 2
        )
        let portraitTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: .zero,
            viewportSize: portraitSize,
            needsGeometryRefresh: true,
            topContentInset: 59,
            bottomContentInset: 34,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 7
        )
        let rotationTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: portraitSize,
            viewportSize: landscapeSize,
            needsGeometryRefresh: false,
            bottomContentInset: 21,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 7
        )
        let returnTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: landscapeSize,
            viewportSize: portraitSize,
            needsGeometryRefresh: false,
            topContentInset: 59,
            bottomContentInset: 34,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 7
        )
        let portrait = try XCTUnwrap(portraitTransition.layout)
        let landscape = try XCTUnwrap(rotationTransition.layout)
        let returnedPortrait = try XCTUnwrap(returnTransition.layout)

        XCTAssertTrue(portraitTransition.needsInitialLayout)
        XCTAssertTrue(rotationTransition.geometryChanged)
        XCTAssertFalse(rotationTransition.needsInitialLayout)
        XCTAssertEqual(rotationTransition.retainedFocusTokenIndex, 7)
        XCTAssertTrue(returnTransition.geometryChanged)
        XCTAssertEqual(returnTransition.retainedFocusTokenIndex, 7)
        XCTAssertEqual(aspectProfile.columnCount, 2)
        XCTAssertEqual(portrait.columnCount, 2)
        XCTAssertEqual(landscape.columnCount, 4)
        XCTAssertEqual(returnedPortrait.columnCount, 2)
        XCTAssertEqual(portrait.rowCount, 6)
        XCTAssertEqual(landscape.rowCount, 3)
        XCTAssertEqual(returnedPortrait.rowCount, 6)
        XCTAssertNotEqual(portrait.uniformItemSize, landscape.uniformItemSize)
        XCTAssertEqual(portrait.prefetchStride, 6)
        XCTAssertEqual(landscape.prefetchStride, 4)
        XCTAssertEqual(returnedPortrait.prefetchStride, 6)
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 3)).maxX,
            landscapeSize.width,
            accuracy: 0.000_001
        )
    }

    func testLargeModeRotationUsesOneAndTwoColumnsAndRetainsFocus() throws {
        let portraitSize = CGSize(width: 430, height: 932)
        let landscapeSize = CGSize(width: 932, height: 430)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 7,
            uniformImageSize: CGSize(width: 210, height: 373),
            columnCount: 1
        )
        let portraitTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: .zero,
            viewportSize: portraitSize,
            needsGeometryRefresh: true,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 4
        )
        let rotationTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: portraitSize,
            viewportSize: landscapeSize,
            needsGeometryRefresh: false,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 4
        )
        let portrait = try XCTUnwrap(portraitTransition.layout)
        let landscape = try XCTUnwrap(rotationTransition.layout)

        XCTAssertEqual(aspectProfile.columnCount, 1)
        XCTAssertEqual(portrait.columnCount, 1)
        XCTAssertEqual(landscape.columnCount, 2)
        XCTAssertEqual(
            portrait.interItemSpacing,
            MobilePlayerBrowserLayout.itemSpacing
        )
        XCTAssertEqual(landscape.interItemSpacing, portrait.interItemSpacing)
        XCTAssertEqual(portrait.rowCount, 7)
        XCTAssertEqual(landscape.rowCount, 4)
        XCTAssertEqual(rotationTransition.retainedFocusTokenIndex, 4)
        XCTAssertEqual(
            try XCTUnwrap(portrait.itemFrame(at: 1)).minY,
            try XCTUnwrap(portrait.itemFrame(at: 0)).maxY
                + portrait.interItemSpacing,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 1)).minX,
            try XCTUnwrap(landscape.itemFrame(at: 0)).maxX
                + landscape.interItemSpacing,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(landscape.itemFrame(at: 1)).maxX,
            landscapeSize.width,
            accuracy: 0.000_001
        )
    }

    func testNonPositiveColumnCountFallsBackToThreeColumns() throws {
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 4,
            uniformImageSize: CGSize(width: 1, height: 1),
            columnCount: 0
        )
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: aspectProfile
        ))

        XCTAssertEqual(
            aspectProfile.columnCount,
            MobilePlayerBrowserLayout.defaultColumnCount
        )
        XCTAssertEqual(
            layout.columnCount,
            MobilePlayerBrowserLayout.defaultColumnCount
        )
        XCTAssertEqual(layout.rowCount, 2)
    }

    func testOverflowingLandscapeColumnCountReturnsNil() {
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 1,
            uniformImageSize: CGSize(width: 1, height: 1),
            columnCount: Int.max
        )

        XCTAssertNil(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 2, height: 1),
            aspectProfile: aspectProfile
        ))
    }

    func testLargeLandscapeColumnCountKeepsPrefetchArithmeticBounded() throws {
        let portraitColumnCount = Int.max / 2
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: 1
            ),
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 1,
                uniformImageSize: CGSize(width: 1, height: 1),
                columnCount: portraitColumnCount
            )
        ))

        XCTAssertEqual(layout.columnCount, portraitColumnCount * 2)
        XCTAssertEqual(
            layout.prefetchStride,
            MobilePlayerBrowserLayout.maximumPrefetchStride
        )
    }

    func testHugeFiniteViewportSaturatesBeforePrefetchMultiplicationCanOverflow() throws {
        let columnCount = Int.max / 2
        let viewportSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 1,
                uniformImageSize: CGSize(width: 1, height: 1),
                columnCount: columnCount
            )
        ))

        XCTAssertEqual(layout.columnCount, columnCount)
        XCTAssertGreaterThan(
            layout.visibleRowCount,
            MobilePlayerBrowserLayout.preferredPrefetchRowCount
        )
        XCTAssertEqual(
            layout.prefetchStride,
            MobilePlayerBrowserLayout.maximumPrefetchStride
        )
    }

    func testViewportTransitionUsesFocusPrecedenceAndRequiresGeometryChange() {
        let viewportSize = CGSize(width: 430, height: 932)
        let aspectProfile = MobilePlayerBrowserAspectProfile(
            itemCount: 40,
            uniformImageSize: CGSize(width: 1, height: 1)
        )
        let interactionTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: viewportSize,
            viewportSize: viewportSize,
            needsGeometryRefresh: true,
            aspectProfile: aspectProfile,
            forcedTokenIndex: 12,
            interactionAnchorTokenIndex: 24,
            focusedTokenIndex: 37
        )
        let forcedTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: viewportSize,
            viewportSize: viewportSize,
            needsGeometryRefresh: true,
            aspectProfile: aspectProfile,
            forcedTokenIndex: 12,
            focusedTokenIndex: 37
        )
        let focusedTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: viewportSize,
            viewportSize: viewportSize,
            needsGeometryRefresh: true,
            aspectProfile: aspectProfile,
            forcedTokenIndex: nil,
            focusedTokenIndex: 37
        )
        let unchangedTransition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: viewportSize,
            viewportSize: viewportSize,
            needsGeometryRefresh: false,
            aspectProfile: aspectProfile,
            forcedTokenIndex: 12,
            interactionAnchorTokenIndex: 24,
            focusedTokenIndex: 37
        )

        XCTAssertEqual(
            interactionTransition.retainedFocusTokenIndex,
            24
        )
        XCTAssertEqual(
            forcedTransition.retainedFocusTokenIndex,
            12
        )
        XCTAssertEqual(
            focusedTransition.retainedFocusTokenIndex,
            37
        )
        XCTAssertTrue(interactionTransition.geometryChanged)
        XCTAssertNotNil(interactionTransition.layout)
        XCTAssertNil(unchangedTransition.retainedFocusTokenIndex)
        XCTAssertFalse(unchangedTransition.geometryChanged)
        XCTAssertNil(unchangedTransition.layout)
    }

    func testMissingAspectMetadataFallsBackToSquare() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 3,
                uniformImageSize: .zero
            )
        ))

        XCTAssertEqual(
            try XCTUnwrap(layout.uniformItemSize).height,
            layout.itemWidth,
            accuracy: 0.000_001
        )
    }

    private func assertLandscapeVariableRows(
        itemImageSizes: [CGSize],
        baseColumnCount: Int,
        expectedRowRatios: [CGFloat]
    ) throws {
        let viewportSize = CGSize(width: 844, height: 390)
        let bottomInset: CGFloat = 20
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            topContentInset: 10,
            bottomContentInset: bottomInset,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemImageSizes: itemImageSizes,
                columnCount: baseColumnCount
            )
        ))
        let rowFrames = try expectedRowRatios.indices.map { rowIndex in
            try XCTUnwrap(
                layout.itemFrame(at: rowIndex * layout.columnCount)
            )
        }
        let finalItemIndex = itemImageSizes.count - 1
        let finalRowFrame = try XCTUnwrap(layout.itemFrame(at: finalItemIndex))

        XCTAssertEqual(layout.columnCount, baseColumnCount * 2)
        XCTAssertEqual(layout.rowCount, expectedRowRatios.count)
        XCTAssertFalse(layout.usesUniformRowHeights)
        XCTAssertEqual(
            layout.cachedVariableRowCount,
            expectedRowRatios.count
        )
        for (rowFrame, expectedRatio) in zip(rowFrames, expectedRowRatios) {
            XCTAssertEqual(
                rowFrame.height,
                layout.itemWidth * expectedRatio,
                accuracy: 0.000_001
            )
        }
        for rowIndex in rowFrames.indices.dropFirst() {
            XCTAssertEqual(
                rowFrames[rowIndex].minY,
                rowFrames[rowIndex - 1].maxY
                    + MobilePlayerBrowserLayout.itemSpacing,
                accuracy: 0.000_001
            )
        }
        XCTAssertEqual(
            try XCTUnwrap(
                layout.itemFrame(at: layout.columnCount - 1)
            ).maxX,
            viewportSize.width,
            accuracy: 0.000_001
        )
        XCTAssertEqual(finalRowFrame.minX, 0, accuracy: 0.000_001)
        XCTAssertEqual(
            layout.contentSize.height,
            finalRowFrame.maxY + bottomInset,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            visibleItemIndices(
                inInteriorOf: finalRowFrame,
                layout: layout
            ),
            [finalItemIndex]
        )
    }

    func testItemLookupByPointMatchesItemFrames() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 120,
                uniformImageSize: CGSize(width: 512, height: 640),
                columnCount: 3
            )
        ))

        for itemIndex in [0, 1, 2, 3, 50, 119] {
            let frame = try XCTUnwrap(layout.itemFrame(at: itemIndex))
            XCTAssertEqual(
                layout.itemIndex(at: CGPoint(x: frame.midX, y: frame.midY)),
                itemIndex
            )
        }
        XCTAssertNil(layout.itemIndex(at: CGPoint(x: 100, y: -50)))
        XCTAssertNil(layout.itemIndex(at: CGPoint(x: 100, y: 1_000_000)))
        XCTAssertNil(layout.itemIndex(at: CGPoint(x: CGFloat.nan, y: 100)))
    }

    func testNearestItemLookupRejectsPointsBeyondTheTolerance() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 120,
                uniformImageSize: CGSize(width: 512, height: 640),
                columnCount: 3
            )
        ))
        let lastInRow = try XCTUnwrap(layout.itemFrame(at: 2))

        XCTAssertEqual(
            layout.nearestItemIndex(
                to: CGPoint(x: lastInRow.maxX + 0.5, y: lastInRow.midY),
                tolerance: 1
            ),
            2,
            "a point inside the tolerance still resolves"
        )
        // `candidateItemIndices` returns whole rows, so nothing bounds the
        // horizontal distance except the tolerance itself.
        XCTAssertNil(layout.nearestItemIndex(
            to: CGPoint(x: lastInRow.maxX + 40, y: lastInRow.midY),
            tolerance: 1
        ))
        // The vertical term has to decide this one: the x lands inside item 0's
        // column, but the point sits far above the first row.
        XCTAssertNil(layout.nearestItemIndex(
            to: CGPoint(x: lastInRow.midX, y: -50),
            tolerance: 1
        ))
    }

    func testNearestItemLookupIncludesExactVerticalToleranceBoundaries() throws {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            topContentInset: 47,
            bottomContentInset: 34,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 120,
                uniformImageSize: CGSize(width: 512, height: 640),
                columnCount: 3
            )
        ))
        let firstFrame = try XCTUnwrap(layout.itemFrame(at: 0))
        let lastItemIndex = layout.itemCount - 1
        let lastFrame = try XCTUnwrap(layout.itemFrame(at: lastItemIndex))

        XCTAssertEqual(
            layout.nearestItemIndex(
                to: CGPoint(x: firstFrame.midX, y: firstFrame.minY - 1),
                tolerance: 1
            ),
            0
        )
        XCTAssertEqual(
            layout.nearestItemIndex(
                to: CGPoint(x: lastFrame.midX, y: lastFrame.maxY + 1),
                tolerance: 1
            ),
            lastItemIndex
        )
        XCTAssertNil(layout.nearestItemIndex(
            to: CGPoint(x: firstFrame.midX, y: firstFrame.minY - 1.0005),
            tolerance: 1
        ))
        XCTAssertNil(layout.nearestItemIndex(
            to: CGPoint(x: lastFrame.midX, y: lastFrame.maxY + 1.0005),
            tolerance: 1
        ))
    }

    private func visibleItemIndices(
        inInteriorOf rowFrame: CGRect,
        layout: MobilePlayerBrowserLayout
    ) -> [Int] {
        let rowInterior = CGRect(
            x: 0,
            y: rowFrame.minY + 1,
            width: layout.contentSize.width,
            height: rowFrame.height - 2
        )
        return layout
            .candidateItemIndices(intersecting: rowInterior)
            .filter {
                layout.itemFrame(at: $0)?.intersects(rowInterior) == true
            }
    }

    func testBoundaryPreservingPivotKeepsRealLayoutRightEdgeAligned() throws {
        let viewportSize = CGSize(width: 402, height: 874)
        func layout(columns: Int) throws -> MobilePlayerBrowserLayout {
            try XCTUnwrap(MobilePlayerBrowserLayout(
                viewportSize: viewportSize,
                aspectProfile: MobilePlayerBrowserAspectProfile(
                    itemCount: 100,
                    uniformImageSize: CGSize(width: 1, height: 1),
                    columnCount: columns
                )
            ))
        }
        let fiveColumnLayout = try layout(columns: 5)
        let oneColumnLayout = try layout(columns: 1)
        let rightLatticeEdge = viewportSize.width
            + MobilePlayerBrowserLayout.itemSpacing

        for (fromLayout, toLayout) in [
            (fiveColumnLayout, oneColumnLayout),
            (oneColumnLayout, fiveColumnLayout),
        ] {
            let transition = try XCTUnwrap(MobilePlayerBrowserGridTransition(
                fromLayout: fromLayout,
                toLayout: toLayout
            ))
            let destinationPitch = toLayout.itemWidth
                + toLayout.interItemSpacing
            let pivot = MobilePlayerBrowserGridTransition
                .boundaryPreservingPivotX(
                    anchorX: viewportSize.width - 1,
                    columnPitchRatio: transition.columnPitchRatio,
                    destinationColumnPitch: destinationPitch,
                    viewportWidth: viewportSize.width
                )

            XCTAssertEqual(pivot, rightLatticeEdge, accuracy: 0.000_1)
            XCTAssertGreaterThan(pivot, viewportSize.width)

            let sourcePitch = fromLayout.itemWidth
                + fromLayout.interItemSpacing
            for boundary in 0...fromLayout.columnCount {
                let sourceX = CGFloat(boundary) * sourcePitch
                let mappedX = pivot
                    + (sourceX - pivot) * transition.columnPitchRatio
                let destinationBoundary = mappedX / destinationPitch
                XCTAssertEqual(
                    destinationBoundary,
                    destinationBoundary.rounded(),
                    accuracy: 0.000_1
                )
            }
        }

        XCTAssertEqual(
            MobilePlayerBrowserGridTransition.boundaryPreservingPivotX(
                anchorX: 123,
                columnPitchRatio: 1,
                destinationColumnPitch: oneColumnLayout.itemWidth
                    + oneColumnLayout.interItemSpacing,
                viewportWidth: viewportSize.width
            ),
            123
        )
    }

    func testLatticeItemShiftIsIntegerAndMatchesPinnedLattices() throws {
        // 3→5 zoom-out on a 402pt viewport with a center pinch, pinned the
        // way the browser pins it: quantized x pivot on both sides, y pinned
        // item-to-item at the anchor. The shift must be the exact integer
        // column/row offset — the bijective Photos assignment.
        let viewportSize = CGSize(width: 402, height: 874)
        let fromLayout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 60,
                uniformImageSize: CGSize(width: 1, height: 1),
                columnCount: 3
            )
        ))
        let toLayout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 60,
                uniformImageSize: CGSize(width: 1, height: 1),
                columnCount: 5
            )
        ))
        let transition = try XCTUnwrap(MobilePlayerBrowserGridTransition(
            fromLayout: fromLayout,
            toLayout: toLayout
        ))
        let pivotX = MobilePlayerBrowserGridTransition
            .boundaryPreservingPivotX(
                anchorX: 201,
                columnPitchRatio: transition.columnPitchRatio,
                destinationColumnPitch: toLayout.itemWidth
                    + toLayout.interItemSpacing,
                viewportWidth: viewportSize.width
            )
        let anchorItem = 10
        let fromAnchorFrame = try XCTUnwrap(
            fromLayout.itemFrame(at: anchorItem)
        )
        let toAnchorFrame = try XCTUnwrap(toLayout.itemFrame(at: anchorItem))
        let latticeMap = transition.latticeMap(
            fromAnchorContentPoint: CGPoint(
                x: pivotX,
                y: fromAnchorFrame.midY
            ),
            toAnchorContentPoint: CGPoint(x: pivotX, y: toAnchorFrame.midY)
        )
        let fromFrameZero = try XCTUnwrap(fromLayout.itemFrame(at: 0))
        let shift = try XCTUnwrap(
            MobilePlayerBrowserGridTransition.latticeItemShift(
                fromLayout: fromLayout,
                toLayout: toLayout,
                mappedLogicalCenterOfItemZero: latticeMap.destinationPoint(
                    fromSource: CGPoint(
                        x: fromFrameZero.midX,
                        y: fromFrameZero.midY
                    )
                )
            )
        )
        // Anchor item 10 sits at (row 3, col 1) in 3 columns and
        // (row 2, col 0) in 5 columns; a center pivot shifts columns by +1.
        XCTAssertEqual(shift.columns, 1)
        XCTAssertEqual(shift.rows, -1)
        // The shift reproduces the lattice map cell-for-cell: every source
        // item's mapped center lands inside its shifted destination item.
        for sourceItem in [3, 4, 5, 9, 14, 20, 28] {
            let sourceFrame = try XCTUnwrap(
                fromLayout.itemFrame(at: sourceItem)
            )
            let mapped = latticeMap.destinationPoint(
                fromSource: CGPoint(
                    x: sourceFrame.midX,
                    y: sourceFrame.midY
                )
            )
            let shifted = (sourceItem / 3 + shift.rows) * 5
                + sourceItem % 3 + shift.columns
            XCTAssertEqual(toLayout.itemIndex(at: mapped), shifted)
        }
        // A mapped center that misses the destination lattice (broken pin)
        // yields no shift.
        XCTAssertNil(
            MobilePlayerBrowserGridTransition.latticeItemShift(
                fromLayout: fromLayout,
                toLayout: toLayout,
                mappedLogicalCenterOfItemZero: latticeMap.destinationPoint(
                    fromSource: CGPoint(
                        x: fromFrameZero.midX
                            + fromLayout.itemWidth / 2,
                        y: fromFrameZero.midY
                    )
                )
            )
        )
    }
}
