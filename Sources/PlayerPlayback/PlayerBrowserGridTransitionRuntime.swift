// ∅ 2026 lil org

import CoreGraphics
import Foundation
import PlayerCatalog

public nonisolated struct PlayerBrowserGridTransitionRuntime: Sendable {
    public typealias Coordinator = PlayerBrowserGridInteractionCoordinator
    public typealias InteractionEffect = Coordinator.Effect

    public struct Configuration: Equatable, Sendable {
        let coverFadeDuration: TimeInterval
        let coverRemovalGrace: TimeInterval
        let rendererFadeDuration: TimeInterval
        let firstImageFadeWindow: TimeInterval

        public init(
            coverFadeDuration: TimeInterval = 0.25,
            coverRemovalGrace: TimeInterval = 0.05,
            rendererFadeDuration: TimeInterval = 0.12,
            firstImageFadeWindow: TimeInterval = 1.5
        ) {
            self.coverFadeDuration = Self.duration(coverFadeDuration)
            self.coverRemovalGrace = Self.duration(coverRemovalGrace)
            self.rendererFadeDuration = Self.duration(rendererFadeDuration)
            self.firstImageFadeWindow = Self.duration(firstImageFadeWindow)
        }

        private static func duration(_ value: TimeInterval) -> TimeInterval {
            value.isFinite ? max(value, 0) : 0
        }
    }

    public struct PinchFrame: Equatable, Sendable {
        let sample: Coordinator.PinchSample
        public let viewLocation: CGPoint

        public init(sample: Coordinator.PinchSample, viewLocation: CGPoint) {
            self.sample = sample
            self.viewLocation = viewLocation
        }

        init(
            scale: CGFloat,
            viewLocation: CGPoint,
            timestamp: TimeInterval
        ) {
            self.init(
                sample: Coordinator.PinchSample(
                    scale: scale,
                    centroidY: viewLocation.y,
                    timestamp: timestamp
                ),
                viewLocation: viewLocation
            )
        }
    }

    public struct Cover: Equatable, Sendable {
        public typealias Generation = UInt64

        public let generation: Generation
        let installedAt: TimeInterval
        public internal(set) var contentOffset: CGPoint
        var removalDeadline: TimeInterval?

        public var id: Generation {
            generation
        }
    }

    public struct Output: Equatable, Sendable {
        public internal(set) var effects: [InteractionEffect] = []
        public internal(set) var appliedPinchFrame: PinchFrame?
        var expiredCoverGeneration: Cover.Generation?

        public var expiredCoverID: Cover.Generation? {
            expiredCoverGeneration
        }

        public var needsRendererFrame: Bool {
            effects.contains {
                switch $0 {
                case .installPlane, .renderZoom, .renderSettle,
                     .renderInteractionFade, .coverPlaneChange, .commitPlane:
                    true
                default:
                    false
                }
            }
        }

        public var commitsPlane: Bool {
            effects.contains {
                if case .commitPlane = $0 { return true }
                return false
            }
        }

        public var rendersGeometry: Bool {
            effects.contains {
                switch $0 {
                case .renderZoom, .renderSettle: true
                default: false
                }
            }
        }

        public var effectQueue: EffectQueue { EffectQueue(effects) }

        var isEmpty: Bool {
            effects.isEmpty
                && appliedPinchFrame == nil
                && expiredCoverGeneration == nil
        }

        mutating func append(_ other: Self) {
            effects += other.effects
            if let appliedPinchFrame = other.appliedPinchFrame {
                self.appliedPinchFrame = appliedPinchFrame
            }
            if let expiredCoverGeneration = other.expiredCoverGeneration {
                self.expiredCoverGeneration = expiredCoverGeneration
            }
        }
    }

    public struct EffectQueue: Sendable {
        private var pending: ArraySlice<InteractionEffect>
        public private(set) var succeeded = true
        public private(set) var needsVisibleCellReload = false

        fileprivate init(_ effects: [InteractionEffect]) {
            pending = effects[...]
        }

        public var current: InteractionEffect? { pending.first }

        public mutating func acknowledge(
            in runtime: inout PlayerBrowserGridTransitionRuntime,
            succeeded effectSucceeded: Bool = true,
            at timestamp: TimeInterval
        ) {
            guard let effect = pending.popFirst() else { return }
            guard effectSucceeded else {
                let recovery = runtime.coordinator.handle(.rendererFailed)
                let retriesDirectly = recovery.contains { effect in
                    if case .applyMode = effect { return true }
                    return false
                }
                succeeded = succeeded && retriesDirectly
                pending = recovery.isEmpty
                    ? [.resetRenderer, .finishInteraction(settlesPosition: false)]
                    : recovery[...]
                return
            }

            runtime.recordRendererEffect(effect, at: timestamp)
            switch effect {
            case .startDisplayLink, .stopDisplayLink, .startInteractionFadeTicks, .stopInteractionFadeTicks:
                prepend(runtime.acknowledgeTimingEffect(effect, at: timestamp).effects)
            case .commitPlane, .applyMode:
                needsVisibleCellReload = true
                prepend(runtime.coordinator.handle(.rendererSucceeded))
            case .discardPlane:
                prepend(runtime.coordinator.handle(.rendererSucceeded))
            case .resetRenderer:
                needsVisibleCellReload = true
            case .reconcileMedia, .finishInteraction:
                needsVisibleCellReload = false
            case .beginInteraction, .coverPlaneChange, .selectionHaptic,
                 .installPlane, .renderZoom, .renderSettle, .renderInteractionFade:
                break
            }
        }

        private mutating func prepend(_ effects: [InteractionEffect]) {
            guard !effects.isEmpty else { return }
            if pending.isEmpty {
                pending = effects[...]
            } else {
                pending.insert(contentsOf: effects, at: pending.startIndex)
            }
        }
    }

    private let configuration: Configuration
    private var coordinator = Coordinator()
    private var pendingPinchFrame: PinchFrame?
    private var settleFramesRequested = false
    private var interactionFadeFramesRequested = false
    private var coverGeneration: Cover.Generation = 0
    public private(set) var activeCover: Cover?
    private var incomingContentAlpha: CGFloat = 0
    private var contentFadeDeadline: TimeInterval?
    private var firstImageFadeDeadline: TimeInterval?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public var phase: Coordinator.Phase {
        coordinator.phase
    }

    public var canBeginPinch: Bool {
        coordinator.canBeginPinch
    }

    public var needsSettleFrames: Bool {
        settleFramesRequested
    }

    public var needsInteractionFadeFrames: Bool {
        interactionFadeFramesRequested
    }

    public var hasPendingPinchFrame: Bool {
        pendingPinchFrame != nil
    }

    public var needsFrames: Bool {
        pendingPinchFrame != nil
            || settleFramesRequested
            || interactionFadeFramesRequested
            || activeCover?.removalDeadline != nil
    }

    public var hasCover: Bool {
        activeCover != nil
    }

    public var blocksSelection: Bool {
        hasCover
    }

    public func fadesFirstImage(at timestamp: TimeInterval) -> Bool {
        guard let firstImageFadeDeadline else { return false }
        return sanitizedTimestamp(timestamp) < firstImageFadeDeadline
    }

    public func planeChangeNeedsVisualCover(at timestamp: TimeInterval) -> Bool {
        incomingContentAlpha > 0 || logicalContentFadeIsActive(at: timestamp)
    }

    public mutating func handle(
        _ event: Coordinator.Event,
        at timestamp: TimeInterval,
        ratioProvider: Coordinator.RatioProvider = { _ in [] }
    ) -> Output {
        var output = Output()
        switch event {
        case .pinchEnded, .pinchCancelled:
            output.append(flushPendingPinch(at: timestamp))
        case .interrupt:
            pendingPinchFrame = nil
        default:
            break
        }
        output.append(process(
            coordinator.handle(event, ratioProvider: ratioProvider)
        ))
        return output
    }

    public mutating func beginPinch(
        _ frame: PinchFrame,
        currentMode: MobileCollectionBrowserGridMode,
        at timestamp: TimeInterval,
        ratioProvider: Coordinator.RatioProvider
    ) -> Output {
        pendingPinchFrame = frame
        return process(
            coordinator.handle(
                .pinchBegan(
                    sample: frame.sample,
                    currentMode: currentMode
                ),
                ratioProvider: ratioProvider
            )
        )
    }

    public mutating func stagePinch(_ frame: PinchFrame) {
        pendingPinchFrame = frame
    }

    public mutating func discardPendingPinch() {
        pendingPinchFrame = nil
    }

    mutating func flushPendingPinch(at timestamp: TimeInterval) -> Output {
        guard let frame = pendingPinchFrame else { return Output() }
        pendingPinchFrame = nil
        var output = process(
            coordinator.handle(.pinchChanged(sample: frame.sample))
        )
        output.appliedPinchFrame = frame
        return output
    }

    public mutating func endPinch(
        scale: CGFloat,
        reduceMotion: Bool,
        timestamp: TimeInterval
    ) -> Output {
        handle(
            .pinchEnded(
                scale: scale,
                reduceMotion: reduceMotion,
                timestamp: timestamp
            ),
            at: timestamp
        )
    }

    public mutating func cancelPinch(
        reduceMotion: Bool,
        at timestamp: TimeInterval
    ) -> Output {
        handle(
            .pinchCancelled(reduceMotion: reduceMotion),
            at: timestamp
        )
    }

    public mutating func advanceFrame(to timestamp: TimeInterval) -> Output {
        let timestamp = sanitizedTimestamp(timestamp)
        var output = flushPendingPinch(at: timestamp)
        if settleFramesRequested {
            output.append(process(
                coordinator.handle(.settleTick(timestamp: timestamp))
            ))
        }
        if interactionFadeFramesRequested {
            output.append(process(
                coordinator.handle(.interactionFadeTick(timestamp: timestamp))
            ))
        }
        if let cover = activeCover,
           let removalDeadline = cover.removalDeadline,
           timestamp >= removalDeadline {
            activeCover = nil
            output.expiredCoverGeneration = cover.generation
        }
        return output
    }

    public mutating func acknowledgeTimingEffect(
        _ effect: InteractionEffect,
        at timestamp: TimeInterval
    ) -> Output {
        switch effect {
        case .startDisplayLink:
            interactionFadeFramesRequested = false
            settleFramesRequested = true
            return process(coordinator.handle(
                .settleStarted(timestamp: sanitizedTimestamp(timestamp))
            ))

        case .stopDisplayLink:
            settleFramesRequested = false

        case .startInteractionFadeTicks:
            interactionFadeFramesRequested = true

        case .stopInteractionFadeTicks:
            interactionFadeFramesRequested = false

        default:
            break
        }
        return Output()
    }

    @discardableResult
    public mutating func installCover(
        contentOffset: CGPoint,
        at timestamp: TimeInterval
    ) -> Cover {
        precondition(coverGeneration < .max)
        coverGeneration += 1
        let cover = Cover(
            generation: coverGeneration,
            installedAt: sanitizedTimestamp(timestamp),
            contentOffset: contentOffset,
            removalDeadline: nil
        )
        activeCover = cover
        return cover
    }

    @discardableResult
    public mutating func beginCoverFade(
        generation: Cover.Generation,
        at timestamp: TimeInterval
    ) -> Cover? {
        guard var cover = activeCover,
              cover.generation == generation else {
            return nil
        }
        cover.removalDeadline = sanitizedTimestamp(timestamp)
            + configuration.coverFadeDuration
            + configuration.coverRemovalGrace
        activeCover = cover
        return cover
    }

    @discardableResult
    public mutating func updateCoverContentOffset(
        generation: Cover.Generation,
        contentOffset: CGPoint
    ) -> Cover? {
        guard var cover = activeCover,
              cover.generation == generation else {
            return nil
        }
        cover.contentOffset = contentOffset
        activeCover = cover
        return cover
    }

    @discardableResult
    public mutating func removeCover(
        generation: Cover.Generation? = nil
    ) -> Cover.Generation? {
        guard let cover = activeCover,
              generation == nil || cover.generation == generation else {
            return nil
        }
        activeCover = nil
        return cover.generation
    }

    public mutating func beginFirstImageFade(at timestamp: TimeInterval) {
        firstImageFadeDeadline = sanitizedTimestamp(timestamp)
            + configuration.firstImageFadeWindow
    }

    public mutating func recordRendererEffect(
        _ effect: InteractionEffect,
        at timestamp: TimeInterval
    ) {
        let timestamp = sanitizedTimestamp(timestamp)
        switch effect {
        case .installPlane:
            incomingContentAlpha = 0
            contentFadeDeadline = nil

        case let .renderSettle(_, _, _, presentationProgress, _):
            let alpha = PlayerBrowserGridCrossfade.incomingContentAlpha(
                settleProgress: presentationProgress
            )
            if presentationProgress > 0 {
                contentFadeDeadline = nil
            } else if incomingContentAlpha > 0 {
                contentFadeDeadline = timestamp
                    + configuration.rendererFadeDuration
            }
            incomingContentAlpha = alpha

        case let .renderInteractionFade(_, presentationProgress):
            incomingContentAlpha = PlayerBrowserGridCrossfade
                .incomingContentAlpha(settleProgress: presentationProgress)
            contentFadeDeadline = nil

        case .renderZoom:
            if incomingContentAlpha > 0 {
                contentFadeDeadline = timestamp
                    + configuration.rendererFadeDuration
            }
            incomingContentAlpha = 0

        case .commitPlane:
            incomingContentAlpha = 0
            contentFadeDeadline = nil

        case .finishInteraction:
            pendingPinchFrame = nil
            settleFramesRequested = false
            interactionFadeFramesRequested = false
            incomingContentAlpha = 0
            contentFadeDeadline = nil

        case .applyMode, .discardPlane, .resetRenderer:
            incomingContentAlpha = 0
            contentFadeDeadline = nil

        default:
            break
        }
    }

    @discardableResult
    public mutating func invalidate() -> Cover.Generation? {
        let removedCoverGeneration = activeCover?.generation
        coordinator = Coordinator()
        pendingPinchFrame = nil
        settleFramesRequested = false
        interactionFadeFramesRequested = false
        activeCover = nil
        incomingContentAlpha = 0
        contentFadeDeadline = nil
        firstImageFadeDeadline = nil
        return removedCoverGeneration
    }

    private func process(_ effects: [InteractionEffect]) -> Output {
        Output(effects: effects)
    }

    private func logicalContentFadeIsActive(
        at timestamp: TimeInterval
    ) -> Bool {
        guard let contentFadeDeadline else { return false }
        return sanitizedTimestamp(timestamp) < contentFadeDeadline
    }

    private func sanitizedTimestamp(_ timestamp: TimeInterval) -> TimeInterval {
        guard timestamp.isFinite else { return 0 }
        return max(timestamp, 0)
    }
}
