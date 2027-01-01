// ∅ 2026 lil org

import Foundation
import os
import Synchronization

@MainActor
final class PlayerStoreChanges {
    typealias Handler = @MainActor (Set<PlayerSyncDomain>) -> Void
    var onCommit: Handler?

    nonisolated init() {}

    func send(_ domains: Set<PlayerSyncDomain>) {
        onCommit?(domains)
    }

    nonisolated func reportRepair(_ domains: Set<PlayerSyncDomain>) {
        Task { @MainActor in send(domains) }
    }
}

nonisolated enum PlayerSyncTimestampPolicy {
    static let maximumFutureSkew: TimeInterval = 24 * 60 * 60
    static let invalidLocalTimestamp = Date.distantPast

    private static let testTime = Atomic<Double>(.nan)

    static var currentDate: Date {
        let time = testTime.load(ordering: .relaxed)
        return time.isNaN ? Date() : Date(timeIntervalSinceReferenceDate: time)
    }

    static func isPlausible(
        _ timestamp: Date,
        relativeTo now: Date
    ) -> Bool {
        timestamp <= now.addingTimeInterval(maximumFutureSkew)
    }

    static func normalizedLocalTimestamp(
        _ timestamp: Date,
        relativeTo now: Date
    ) -> Date {
        isPlausible(timestamp, relativeTo: now)
            ? timestamp
            : invalidLocalTimestamp
    }

    static func logicalClockFloor(
        _ timestamp: Date,
        relativeTo now: Date
    ) -> Date {
        isPlausible(timestamp, relativeTo: now) ? timestamp : now
    }

    static func setCurrentDateForTesting(_ currentDate: Date?) {
        testTime.store(currentDate?.timeIntervalSinceReferenceDate ?? .nan, ordering: .relaxed)
    }
}

nonisolated enum PlayerSyncLogicalClock {
    private enum Family {
        case viewingActivity
        case bookmarks
    }

    private struct State {
        var viewingActivity = Date.distantPast
        var bookmarks = Date.distantPast
        var observedViewing = Date.distantPast
        var viewingCorrection: Date?

        mutating func floor(for family: Family, relativeTo now: Date) -> Date {
            let latest = self[family]
            guard !PlayerSyncTimestampPolicy.isPlausible(latest, relativeTo: now) else { return latest }
            guard family == .viewingActivity else { return now }

            // Reserve the first corrected tick for deferred openings, before any new page turns.
            let prior = PlayerSyncTimestampPolicy.normalizedLocalTimestamp(observedViewing, relativeTo: now)
            let corrected = max(now, Date(timeIntervalSinceReferenceDate: prior.timeIntervalSinceReferenceDate.nextUp))
            viewingCorrection = corrected
            return corrected
        }

        subscript(family: Family) -> Date {
            get {
                switch family {
                case .viewingActivity: viewingActivity
                case .bookmarks: bookmarks
                }
            }
            set {
                switch family {
                case .viewingActivity: viewingActivity = newValue
                case .bookmarks: bookmarks = newValue
                }
            }
        }
    }

    nonisolated private static let highWaterMarks = OSAllocatedUnfairLock(
        initialState: State()
    )

    static func observe(_ timestamp: Date, for domain: PlayerSyncDomain) {
        let now = PlayerSyncTimestampPolicy.currentDate
        let observedTimestamp = PlayerSyncTimestampPolicy.logicalClockFloor(
            timestamp,
            relativeTo: now
        )
        let family = family(for: domain)
        highWaterMarks.withLock { highWaterMarks in
            let floor = highWaterMarks.floor(for: family, relativeTo: now)
            if family == .viewingActivity { highWaterMarks.observedViewing = observedTimestamp }
            highWaterMarks[family] = max(floor, observedTimestamp)
        }
    }

    static func openingTimestamp(_ reserved: Date) -> Date {
        let now = PlayerSyncTimestampPolicy.currentDate
        guard !PlayerSyncTimestampPolicy.isPlausible(reserved, relativeTo: now) else { return reserved }
        return highWaterMarks.withLock { $0.viewingCorrection ?? now }
    }

    static func next(for domain: PlayerSyncDomain, after timestamp: Date? = nil) -> Date {
        let now = PlayerSyncTimestampPolicy.currentDate
        let family = family(for: domain)
        return highWaterMarks.withLock { highWaterMarks in
            let floor = max(
                highWaterMarks.floor(for: family, relativeTo: now),
                timestamp.map {
                    PlayerSyncTimestampPolicy.logicalClockFloor(
                        $0,
                        relativeTo: now
                    )
                } ?? .distantPast
            )
            let nextTimestamp = now > floor
                ? now
                : Date(
                    timeIntervalSinceReferenceDate: floor
                        .timeIntervalSinceReferenceDate
                        .nextUp
                )
            highWaterMarks[family] = nextTimestamp
            return nextTimestamp
        }
    }

    static func resetForTesting() {
        highWaterMarks.withLock { $0 = State() }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil)
    }

    private static func family(for domain: PlayerSyncDomain) -> Family {
        switch domain {
        case .viewingProgress, .continueViewingState:
            return .viewingActivity
        case .bookmarks:
            return .bookmarks
        }
    }
}

@_spi(Testing) public nonisolated enum PlayerSyncMergeResult: Equatable, Sendable {
    case ignored
    case localChanged
    case remoteWasStale
    case remoteWasUntrusted(localChanged: Bool)
    case remoteWasPartiallyUntrusted(localChanged: Bool)

    var didChangeLocalValue: Bool {
        switch self {
        case .localChanged:
            true
        case .remoteWasUntrusted(let changed), .remoteWasPartiallyUntrusted(let changed):
            changed
        case .ignored, .remoteWasStale:
            false
        }
    }

    var shouldMirrorLocalValue: Bool {
        switch self {
        case .localChanged, .remoteWasStale, .remoteWasPartiallyUntrusted:
            true
        case .ignored, .remoteWasUntrusted:
            false
        }
    }
}

nonisolated enum PlayerSyncDomain: CaseIterable, Hashable, Sendable {
    case viewingProgress
    case continueViewingState
    case bookmarks

    var key: String {
        switch self {
        case .viewingProgress:
            return "playerViewingProgressByCollectionId"
        case .continueViewingState:
            return "playerContinueViewingState"
        case .bookmarks:
            return "playerBookmarksByCollectionId"
        }
    }

    var cloudKitRecordName: String {
        switch self {
        case .viewingProgress:
            return "player-viewing-progress"
        case .continueViewingState:
            return "player-continue-viewing-state"
        case .bookmarks:
            return "player-bookmarks"
        }
    }

    var logLabel: String {
        switch self {
        case .viewingProgress:
            return "viewing progress"
        case .continueViewingState:
            return "continue viewing state"
        case .bookmarks:
            return "bookmark"
        }
    }
}
