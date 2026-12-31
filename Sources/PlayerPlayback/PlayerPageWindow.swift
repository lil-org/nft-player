public nonisolated struct PlayerPageWindow<Page> {
    private static var threshold: Int { 1_000 }
    private static var radius: Int { 300 }

    public let pages: [Page]
    public let centerIndex: Int
    private let hasEarlierPositions: Bool
    private let hasLaterPositions: Bool

    public init(singlePage: Page) {
        pages = [singlePage]
        centerIndex = 0
        hasEarlierPositions = false
        hasLaterPositions = false
    }

    public init?(
        around position: PlayerPagePosition,
        within bounds: ClosedRange<Int>,
        advance: (PlayerPagePosition, PlayerPagerDirection) -> PlayerPagePosition? = { $0.advanced(by: $1.rawValue) },
        pageAt: (PlayerPagePosition) -> Page?
    ) {
        guard bounds.contains(position.position), let center = pageAt(position) else { return nil }
        let (distance, overflow) = bounds.upperBound.subtractingReportingOverflow(bounds.lowerBound)
        let radius = overflow || distance >= Self.threshold ? Self.radius : distance
        var pages = [Page]()
        pages.reserveCapacity(overflow ? radius * 2 + 1 : min(radius * 2, distance) + 1)
        var lower = position
        while lower.position > bounds.lowerBound, pages.count < radius {
            guard let previous = advance(lower, .back),
                  previous.position < lower.position, bounds.contains(previous.position) else { break }
            lower = previous
            if let page = pageAt(lower) { pages.append(page) }
        }
        pages.reverse()
        centerIndex = pages.count
        pages.append(center)
        var upper = position
        while upper.position < bounds.upperBound, pages.count <= centerIndex + radius {
            guard let next = advance(upper, .forward),
                  next.position > upper.position, bounds.contains(next.position) else { break }
            upper = next
            if let page = pageAt(upper) { pages.append(page) }
        }
        self.pages = pages
        hasEarlierPositions = lower.position > bounds.lowerBound && centerIndex == radius
        hasLaterPositions = upper.position < bounds.upperBound && pages.count == centerIndex + radius + 1
    }

    public func needsRecentering(at index: Int) -> Bool {
        let margin = Self.radius / 4
        return (hasEarlierPositions && index <= margin)
            || (hasLaterPositions && pages.count - 1 - index <= margin)
    }
}
