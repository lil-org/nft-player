import Foundation

public nonisolated struct PlayerBrowserGridDestinationPlan: Sendable {
    private typealias Geometry = MobilePlayerBrowserVisualLayoutGeometry

    private struct Projection: Sendable {
        let source: Geometry
        let destination: Geometry
        let latticeMap: MobilePlayerBrowserGridLatticeMap
        let shift: (columns: Int, rows: Int)?

        init(source: Geometry, destination: Geometry, latticeMap: MobilePlayerBrowserGridLatticeMap) {
            self.source = source
            self.destination = destination
            self.latticeMap = latticeMap

            func pitchRatio(from: CGFloat, to: CGFloat) -> CGFloat {
                (to + destination.layout.interItemSpacing) / (from + source.layout.interItemSpacing)
            }

            guard source.mirrorsHorizontally == destination.mirrorsHorizontally,
                  let from = source.layout.uniformItemSize,
                  let to = destination.layout.uniformItemSize,
                  latticeMap.columnPitchRatio == pitchRatio(from: from.width, to: to.width),
                  latticeMap.rowPitchRatio == pitchRatio(from: from.height, to: to.height),
                  let frame = source.itemFrame(at: 0) else {
                shift = nil
                return
            }
            let center = latticeMap.destinationPoint(fromSource: CGPoint(x: frame.midX, y: frame.midY))
            shift = MobilePlayerBrowserGridTransition.latticeItemShift(
                fromLayout: source.layout,
                toLayout: destination.layout,
                mappedLogicalCenterOfItemZero: destination.mirroredPoint(center)
            )
        }

        func candidate(for item: Int) -> Int? {
            guard let shift else {
                guard let frame = source.itemFrame(at: item) else { return nil }
                let center = CGPoint(x: frame.midX, y: frame.midY)
                return destination.nearestItemIndex(to: latticeMap.destinationPoint(fromSource: center))
            }

            guard (0..<source.layout.itemCount).contains(item) else { return nil }
            let fromColumns = source.layout.columnCount
            let (column, columnOverflow) = (item % fromColumns).addingReportingOverflow(shift.columns)
            let (row, rowOverflow) = (item / fromColumns).addingReportingOverflow(shift.rows)
            guard !columnOverflow, !rowOverflow else { return nil }
            let items = destination.layout.itemIndices(inRow: row)
            guard (0..<items.count).contains(column) else { return nil }
            return items.lowerBound + column
        }
    }

    private let projection: Projection
    public private(set) var selection: PlayerBrowserGridDetailSelection
    public let destinationBySource: [Int: Int]
    public let sourceByDestination: [Int: Int]
    public let selectedDestinationRange: Range<Int>

    public var usesLatticeShift: Bool { projection.shift != nil }

    public init(
        source: MobilePlayerBrowserVisualLayoutGeometry,
        destination: MobilePlayerBrowserVisualLayoutGeometry,
        latticeMap: MobilePlayerBrowserGridLatticeMap,
        selection: PlayerBrowserGridDetailSelection
    ) {
        self.init(
            projection: Projection(source: source, destination: destination, latticeMap: latticeMap),
            selection: selection
        )
    }

    private init(projection: Projection, selection: PlayerBrowserGridDetailSelection) {
        self.projection = projection
        self.selection = selection
        var sources = [Int: Int](minimumCapacity: selection.selected.count)
        var destinations = [Int: Int](minimumCapacity: selection.selected.count)
        var first = Int.max
        var last = -1
        for source in selection.selected {
            guard let destination = projection.candidate(for: source) else { continue }
            if let owner = sources[destination] {
                guard selection.sourceItemPrecedes(source, owner) else { continue }
                destinations.removeValue(forKey: owner)
            }
            sources[destination] = source
            destinations[source] = destination
            first = min(first, destination)
            last = max(last, destination)
        }
        sourceByDestination = sources
        destinationBySource = destinations
        selectedDestinationRange = first <= last ? first..<(last + 1) : 0..<0
    }

    public func update(
        for selection: PlayerBrowserGridDetailSelection
    ) -> (plan: Self, invalidatedSourceItems: Set<Int>)? {
        guard selection != self.selection else { return nil }
        if usesLatticeShift, selection.selected == self.selection.selected {
            var plan = self
            plan.selection = selection
            return (plan, [])
        }
        let plan = Self(projection: projection, selection: selection)
        var invalidated = self.selection.selected.subtracting(selection.selected)
        if !usesLatticeShift {
            for (source, destination) in destinationBySource where plan.destinationBySource[source] != destination {
                invalidated.insert(source)
            }
            for (source, destination) in plan.destinationBySource where destinationBySource[source] != destination {
                invalidated.insert(source)
            }
        }
        return (plan, invalidated)
    }
}
