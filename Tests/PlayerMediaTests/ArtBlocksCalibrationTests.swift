import Foundation
import XCTest
@testable import PlayerMedia

final class ArtBlocksCalibrationTests: XCTestCase {
    private typealias Calibration = ArtBlocksCalibration

    private func key(
        _ token: String = "0", collection: String = "art", scale: CGFloat = 4,
        size: CGSize = CGSize(width: 400, height: 200)
    ) -> Calibration.Key {
        .init(collectionId: collection, tokenId: token, screenScale: scale, viewportSize: size)
    }

    private func report(
        _ factor: Double, bitmap: Double = 100, width: Double = 200, height: Double = 40, scale: Double = 1
    ) -> [String: Any] {
        [
            "factor": factor, "canvasWidth": bitmap, "canvasHeight": bitmap,
            "cssWidth": width, "cssHeight": height, "viewportScale": scale
        ]
    }

    func testDensityHonorsTheMaximumLogicalDimension() {
        XCTAssertEqual(Calibration(key: key(), pixelDensity: 2, maximumLogicalDimension: 800).initialZoom, 0.5)
        XCTAssertEqual(Calibration(key: key(), pixelDensity: 2, maximumLogicalDimension: 799).initialZoom, 1)
        XCTAssertEqual(Calibration(key: key(), pixelDensity: 0.5).initialZoom, 0.25)
        for invalid in [0, -1, Double.infinity, Double.nan] {
            XCTAssertEqual(Calibration(key: key(), pixelDensity: invalid).initialZoom, 1)
        }
    }

    func testSavedZoomIsClampedAndFixedResolutionOverridesIt() {
        let logicalSize = CGSize(width: 500, height: 400)
        func restored(_ zoom: CGFloat, fixed: Bool = false) -> Calibration {
            Calibration(key: key(), logicalRenderSize: logicalSize, pixelDensity: 1,
                        fixedResolution: fixed, saved: .init(zoom: zoom, ignoresReports: false))
        }
        XCTAssertEqual(restored(0.4).initialZoom, 0.4)
        XCTAssertEqual(restored(0.1).initialZoom, 0.25)
        XCTAssertEqual(restored(0.9).initialZoom, 0.5)
        var fixed = restored(0.4, fixed: true)
        XCTAssertEqual(fixed.preferredZoom, 0.5)
        XCTAssertEqual(fixed.initialZoom, fixed.preferredZoom)
        XCTAssertTrue(fixed.ignoresReports)
        XCTAssertEqual(fixed.evaluate(report(2), pageZoom: fixed.initialZoom), .ignore)
        var saved = Calibration(key: key(), saved: .init(zoom: 0.5, ignoresReports: true))
        XCTAssertEqual(saved.evaluate(report(1), pageZoom: 0.5), .ignore)
    }

    func testFittedZoomBelowOneDevicePixelIsAlsoTheRevertTarget() {
        var calibration = Calibration(
            key: key(scale: 2), logicalRenderSize: CGSize(width: 1600, height: 800),
            pixelDensity: 1, saved: .init(zoom: 0.5, ignoresReports: false)
        )
        XCTAssertEqual(calibration.preferredZoom, 0.25)
        XCTAssertEqual(calibration.initialZoom, 0.25)
        XCTAssertEqual(calibration.evaluate(report(2), pageZoom: 0.25), .revert)
        XCTAssertTrue(calibration.ignoresReports)
    }

    func testInvalidMeasurementsDoNotConsumeCorrections() {
        var calibration = Calibration(key: key())
        for invalid in [0, -1, Double.infinity, Double.nan] {
            for field in report(2).keys {
                var body = report(2)
                body[field] = invalid
                XCTAssertEqual(calibration.evaluate(body, pageZoom: 1), .ignore, field)
            }
            XCTAssertEqual(calibration.evaluate(report(2), pageZoom: CGFloat(invalid)), .ignore)
        }
        var valid = report(2)
        valid["viewportScale"] = nil
        XCTAssertEqual(calibration.evaluate(valid, pageZoom: 1), .reload(0.5))
    }

    func testAcceptanceAndMinimumZoomBoundaries() {
        var calibration = Calibration(key: key())
        XCTAssertEqual(calibration.evaluate(report(1.02), pageZoom: 0.25), .accept)
        XCTAssertEqual(calibration.evaluate(report(1.021), pageZoom: 0.250002), .reload(0.25))
        var atMinimum = Calibration(key: key())
        XCTAssertEqual(atMinimum.evaluate(report(1.021), pageZoom: 0.250001), .revert)
        XCTAssertTrue(atMinimum.ignoresReports)
        XCTAssertEqual(atMinimum.evaluate(report(1), pageZoom: 1), .ignore)
    }

    func testSuccessiveDocumentsMustImproveAndGetAtMostTwoCorrections() {
        var calibration = Calibration(key: key())
        XCTAssertEqual(calibration.evaluate(report(2), pageZoom: 1), .reload(0.5))
        var stalled = calibration
        XCTAssertEqual(stalled.evaluate(report(1.96, bitmap: 150, scale: 2), pageZoom: 0.5), .revert)
        XCTAssertEqual(calibration.evaluate(report(1.25, bitmap: 150, scale: 2), pageZoom: 0.5), .reload(0.4))
        XCTAssertEqual(calibration.evaluate(report(1.1, bitmap: 200, scale: 2.5), pageZoom: 0.4), .revert)
    }

    func testLateLayersShareTheDocumentCorrectionBudgetAfterAcceptance() {
        var calibration = Calibration(key: key())
        XCTAssertEqual(calibration.evaluate(report(1.25), pageZoom: 1), .reload(0.8))
        XCTAssertEqual(calibration.evaluate(report(1, bitmap: 125, scale: 1.25), pageZoom: 0.8), .accept)
        XCTAssertEqual(calibration.evaluate(report(2), pageZoom: 0.8), .reload(0.4))
        XCTAssertEqual(calibration.evaluate(report(1, bitmap: 200, scale: 2), pageZoom: 0.4), .accept)
        XCTAssertEqual(calibration.evaluate(report(1.1), pageZoom: 0.4), .revert)
    }

    func testCorrectionFollowsThePreviouslyMeasuredSurfaceWhenTheWorstCanvasChanges() {
        var calibration = Calibration(key: key())
        var first = report(2)
        first["measuredSurfaceKey"] = "a"
        XCTAssertEqual(calibration.evaluate(first, pageZoom: 1), .reload(0.5))
        var second = report(1, scale: 2)
        second["measuredSurfaceKey"] = "b"
        var other = second
        other["key"] = "b"
        second["surfaces"] = [other]
        XCTAssertEqual(calibration.evaluate(second, pageZoom: 0.5), .ignore)
        var original = report(1, bitmap: 200)
        original["key"] = "a"
        original["cssWidth"] = Double.nan
        second["surfaces"] = [other, original]
        XCTAssertEqual(calibration.evaluate(second, pageZoom: 0.5), .ignore)
        original["cssWidth"] = 200.0
        second["surfaces"] = [other, original]
        XCTAssertEqual(calibration.evaluate(second, pageZoom: 0.5), .accept)
    }

    func testBitmapGrowthMustPreserveDisplayedSizeAfterPageAndViewportScaling() {
        var prior = Calibration(key: key())
        XCTAssertEqual(prior.evaluate(report(2), pageZoom: 1), .reload(0.5))
        func decide(_ body: [String: Any]) -> Calibration.Decision {
            var copy = prior
            return copy.evaluate(body, pageZoom: 0.5)
        }
        var grown = report(1, bitmap: 101, width: 205, height: 38, scale: 2)
        XCTAssertEqual(decide(grown), .revert)
        grown["canvasHeight"] = 102.0
        XCTAssertEqual(decide(grown), .accept)
        XCTAssertEqual(decide(report(1, bitmap: 200, width: 206, scale: 2)), .revert)
        XCTAssertEqual(decide(report(1, bitmap: 200, height: 37, scale: 2)), .revert)
        XCTAssertEqual(decide(report(1, bitmap: 200)), .revert)
    }

    func testCacheSeparatesArtworkAndViewportAndRefreshesRewrittenKeys() {
        var cache = Calibration.Cache()
        for index in 0..<256 { cache[key(String(index))] = 0.5 }
        XCTAssertNil(cache[key(collection: "other")])
        XCTAssertNil(cache[key(scale: 2)])
        XCTAssertNil(cache[key(size: CGSize(width: 400.1, height: 200))])
        cache[key()] = 0.75
        cache[key("256")] = 1
        XCTAssertEqual(cache[key()], 0.75)
        XCTAssertNil(cache[key("1")])
        XCTAssertEqual(cache[key("2")], 0.5)
        XCTAssertEqual(cache[key("256")], 1)
        cache[key()] = nil
        XCTAssertNil(cache[key()])
    }
}
