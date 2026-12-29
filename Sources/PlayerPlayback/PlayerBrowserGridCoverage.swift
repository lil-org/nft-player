import Foundation

public nonisolated struct PlayerBrowserGridDetailSelection: Equatable, Sendable {
    public let viewport: Set<Int>
    public let selected: Set<Int>

    public func sourceItemPrecedes(_ lhs: Int, _ rhs: Int) -> Bool {
        let leftVisible = viewport.contains(lhs)
        let rightVisible = viewport.contains(rhs)
        return leftVisible == rightVisible ? lhs < rhs : leftVisible
    }

    public init(
        corrected: [Int] = [],
        visible: [Int],
        margin: [Int]? = nil,
        previous: Set<Int> = [],
        anchor: Int,
        limit: Int = PlayerBrowserGridRenderBudget.maximumVisualCellCount
    ) {
        var items = Set<Int>()
        func include(_ candidates: [Int]) {
            guard items.count < limit, !candidates.isEmpty else { return }
            let available = limit - items.count
            let remaining = Set(candidates.lazy.filter { $0 >= 0 }).subtracting(items)
            if remaining.count <= available {
                items.formUnion(remaining)
            } else {
                items.formUnion(PlayerBrowserGridDetailPlan(
                    candidateItemIndices: Array(remaining), anchorItemIndex: anchor, maximumCount: available
                ).itemIndices)
            }
        }
        include(corrected)
        include(visible)
        viewport = items
        if margin == nil, items.isSubset(of: previous), previous.count <= limit {
            selected = previous
        } else {
            include(margin ?? Array(previous))
            selected = items
        }
    }
}

public nonisolated struct PlayerBrowserGridPlaneCoverage: Sendable {
    public enum Plane: Sendable { case source, destination }

    public struct Window: Equatable, Sendable {
        public let coverageRect: CGRect
        public let visualCellRect: CGRect
        public let viewport: CGRect

        public func plan(
            geometry: MobilePlayerBrowserVisualLayoutGeometry,
            latticeMap: MobilePlayerBrowserGridLatticeMap,
            coveredItems: Set<Int>,
            retainedCellCount: Int = 0
        ) -> PlayerBrowserGridPhantomPlan {
            let limit = PlayerBrowserGridRenderBudget.maximumVisualCellCount - retainedCellCount
            var count = 0
            if limit > 0 {
                for item in geometry.layout.candidateItemIndices(intersecting: visualCellRect)
                where !coveredItems.contains(item) && geometry.itemFrame(at: item)?.intersects(visualCellRect) == true {
                    count += 1
                    if count == limit { break }
                }
            }
            return PlayerBrowserGridPhantomPlan(
                destinationGeometry: geometry,
                latticeMap: latticeMap,
                coverageRect: coverageRect,
                priorityRect: viewport,
                coveredDestinationItems: coveredItems,
                maximumCellCount: count
            )
        }
    }

    private let plane: Plane
    private var structural = PlayerBrowserGridPhantomCoverage()
    private var visual = PlayerBrowserGridPhantomCoverage()

    public init(_ plane: Plane) { self.plane = plane }

    public var installedRect: CGRect? { structural.installedRect }

    public mutating func reset() {
        structural.reset()
        visual.reset()
    }

    public mutating func resetPriority() { visual.reset() }

    private func requiredRect(for viewport: CGRect) -> CGRect {
        switch plane {
        case .source: viewport
        case .destination: viewport.insetBy(dx: -viewport.width / 4, dy: -viewport.height / 2)
        }
    }

    public func window(for viewport: CGRect) -> Window {
        Window(
            coverageRect: structural.installedRect ?? requiredRect(for: viewport),
            visualCellRect: visual.installedRect ?? viewport,
            viewport: viewport
        )
    }

    public mutating func extend(viewport: CGRect) -> Window? {
        let coverage = structural.replacementRect(
            requiredRect: requiredRect(for: viewport),
            buffer: CGSize(width: plane == .source ? viewport.width / 2 : 0, height: viewport.height / 2)
        )
        let priority = visual.replacementRect(
            requiredRect: viewport, buffer: Self.priorityBuffer(for: viewport)
        )
        guard coverage != nil || priority != nil else { return nil }
        return window(for: viewport)
    }

    public static func priorityBuffer(for viewport: CGRect) -> CGSize {
        CGSize(width: viewport.width / 4, height: viewport.height / 4)
    }
}

public nonisolated struct PlayerBrowserGridForeground: Sendable {
    public enum Eligibility: Sendable { case current, terminal }

    let viewport: CGRect
    let currentCoverage: CGRect
    let terminalCoverage: CGRect
    let destination: MobilePlayerBrowserVisualLayoutGeometry

    public init?(
        viewport: CGRect,
        terminalViewport: CGRect,
        destination: MobilePlayerBrowserVisualLayoutGeometry,
        current: inout PlayerBrowserGridPhantomCoverage,
        terminal: inout PlayerBrowserGridPhantomCoverage,
        refreshing: Bool
    ) {
        if refreshing {
            let currentChanged = current.updateForeground(viewport)
            let terminalChanged = terminal.updateForeground(terminalViewport)
            guard currentChanged || terminalChanged,
                  current.installedRect != nil, terminal.installedRect != nil else { return nil }
        }
        self.viewport = viewport
        self.destination = destination
        currentCoverage = current.installedRect ?? viewport
        terminalCoverage = terminal.installedRect ?? terminalViewport
    }

    public func eligibility(for item: Int, cellFrame: CGRect?) -> Eligibility? {
        if let cellFrame {
            if PlayerBrowserGridGeometry.visibleRect(cellFrame, clippedTo: viewport) != nil { return .current }
            if PlayerBrowserGridGeometry.visibleRect(cellFrame, clippedTo: currentCoverage) != nil { return .terminal }
        }
        guard let frame = destination.itemFrame(at: item),
              PlayerBrowserGridGeometry.visibleRect(frame, clippedTo: terminalCoverage) != nil else { return nil }
        return .terminal
    }
}

private extension PlayerBrowserGridPhantomCoverage {
    mutating func updateForeground(_ viewport: CGRect) -> Bool {
        let buffer = PlayerBrowserGridPlaneCoverage.priorityBuffer(for: viewport)
        let target = viewport.insetBy(dx: -buffer.width, dy: -buffer.height)
        if let installedRect,
           installedRect.width > target.width + buffer.width || installedRect.height > target.height + buffer.height {
            reset()
        }
        return replacementRect(requiredRect: viewport, buffer: buffer) != nil
    }
}
