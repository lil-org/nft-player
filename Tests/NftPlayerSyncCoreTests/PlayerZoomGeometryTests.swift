import CoreGraphics
import XCTest
@testable import NftPlayerSyncCore

final class PlayerZoomGeometryTests: XCTestCase {
    func testFittedImageStaysCenteredWithSymmetricInsets() throws {
        let imageSize = CGSize(width: 300, height: 120)
        let geometry = PlayerZoomGeometry(
            viewportSize: CGSize(width: 300, height: 400),
            allowedContentRect: CGRect(origin: .zero, size: imageSize)
        )

        XCTAssertEqual(geometry.resetOffset, CGPoint(x: 0, y: -140))
        XCTAssertEqual(geometry.clampedOffset(CGPoint(x: 80, y: -30)), geometry.resetOffset)
        let insets = try XCTUnwrap(geometry.contentInsets(for: imageSize))
        XCTAssertEqual(insets.top, 140)
        XCTAssertEqual(insets.left, 0)
        XCTAssertEqual(insets.bottom, 140)
        XCTAssertEqual(insets.right, 0)
    }

    func testScaledCardRestrictsPanningToItsInsetContent() throws {
        let geometry = PlayerZoomGeometry(
            viewportSize: CGSize(width: 300, height: 400),
            allowedContentRect: CGRect(x: 20, y: 40, width: 250, height: 300),
            contentScale: 2
        )

        XCTAssertEqual(geometry.xRange, 40...240)
        XCTAssertEqual(geometry.yRange, 80...280)
        XCTAssertEqual(geometry.resetOffset, CGPoint(x: 40, y: 80))
        XCTAssertEqual(geometry.clampedOffset(CGPoint(x: 0, y: 350)), CGPoint(x: 40, y: 280))
        XCTAssertEqual(geometry.clampedOffset(CGPoint(x: 300, y: 0)), CGPoint(x: 240, y: 80))
        let insets = try XCTUnwrap(geometry.contentInsets(for: CGSize(width: 600, height: 800)))
        XCTAssertEqual(insets.top, -80)
        XCTAssertEqual(insets.left, -40)
        XCTAssertEqual(insets.bottom, -120)
        XCTAssertEqual(insets.right, -60)
    }

    func testBoundedRectCentersOnlyTheAxisThatFits() {
        let geometry = PlayerZoomGeometry(
            viewportSize: CGSize(width: 100, height: 160),
            allowedContentRect: CGRect(x: 20, y: 40, width: 210, height: 60)
        )

        XCTAssertEqual(
            geometry.boundedRect(centeredAt: CGPoint(x: 100, y: 90)),
            CGRect(x: 50, y: -10, width: 100, height: 160)
        )
        XCTAssertEqual(geometry.boundedRect(centeredAt: .zero).origin, CGPoint(x: 20, y: -10))
        XCTAssertEqual(
            geometry.boundedRect(centeredAt: CGPoint(x: 500, y: 500)).origin,
            CGPoint(x: 130, y: -10)
        )
    }

    func testEmptyViewportResetsBothAxesAndLeavesInsetsAlone() {
        let geometry = PlayerZoomGeometry(
            viewportSize: CGSize(width: 300, height: 0),
            allowedContentRect: CGRect(x: 10, y: 20, width: 600, height: 800)
        )

        XCTAssertEqual(geometry.resetOffset, .zero)
        XCTAssertEqual(geometry.clampedOffset(CGPoint(x: 50, y: 70)), .zero)
        XCTAssertNil(geometry.contentInsets(for: CGSize(width: 600, height: 800)))
    }
}
