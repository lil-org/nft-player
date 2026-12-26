import Foundation
import PlayerMedia
import XCTest

final class PlayerVideoSignalsTests: XCTestCase {
    private let id = UUID()

    private func url(_ event: String, position: String) -> URL {
        URL(string: "\(PlayerVideoSignals.urlScheme)://\(event)/\(id.uuidString)?position=\(position)")!
    }

    func testPlaybackSignalsBelongToOneDocument() {
        let progress = url("presented", position: "0.03")
        let stall = url("stall", position: "3.125")
        let startupFailure = url("error", position: "0")
        let failure = url("error", position: "5.75")
        XCTAssertEqual(PlayerVideoSignals.signal(from: progress, id: id), .presented)
        XCTAssertEqual(PlayerVideoSignals.signal(from: stall, id: id), .stall(3.125))
        XCTAssertEqual(PlayerVideoSignals.signal(from: startupFailure, id: id), .error(0))
        XCTAssertEqual(PlayerVideoSignals.signal(from: failure, id: id), .error(5.75))
        for url in [progress, stall, startupFailure, failure] {
            XCTAssertNil(PlayerVideoSignals.signal(from: url, id: UUID()))
        }
    }

    func testMalformedSignalsCannotInterruptPlayback() {
        for position in ["", "-1", "NaN", "Infinity", "1&position=2"] {
            XCTAssertNil(PlayerVideoSignals.signal(from: url("error", position: position), id: id))
            XCTAssertNil(PlayerVideoSignals.signal(from: url("stall", position: position), id: id))
        }
        XCTAssertNil(PlayerVideoSignals.signal(from: url("waiting", position: "1"), id: id))
        let other = URL(string: "https://error/\(id.uuidString)?position=1")!
        XCTAssertNil(PlayerVideoSignals.signal(from: other, id: id))
    }
}
