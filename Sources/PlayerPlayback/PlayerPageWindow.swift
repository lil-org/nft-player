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
        around position: Int,
        firstTokenPosition: Int,
        lastTokenPosition: Int,
        pageAt: (Int) -> Page?
    ) {
        let firstPosition = min(firstTokenPosition, 0)
        guard firstTokenPosition <= lastTokenPosition,
              position >= firstPosition, position <= lastTokenPosition,
              let center = pageAt(position) else { return nil }

        let distance = lastTokenPosition - firstPosition
        let radius = distance >= Self.threshold ? Self.radius : distance
        var pages = [Page]()
        pages.reserveCapacity(min(radius * 2, distance) + 1)
        var lower = position
        while lower > firstPosition, pages.count < radius {
            lower -= 1
            if let page = pageAt(lower) { pages.append(page) }
        }
        pages.reverse()
        centerIndex = pages.count
        pages.append(center)
        var upper = position
        while upper < lastTokenPosition, pages.count <= centerIndex + radius {
            upper += 1
            if let page = pageAt(upper) { pages.append(page) }
        }
        self.pages = pages
        hasEarlierPositions = lower > firstPosition
        hasLaterPositions = upper < lastTokenPosition
    }

    public func needsRecentering(at index: Int) -> Bool {
        let margin = Self.radius / 4
        return (hasEarlierPositions && index <= margin)
            || (hasLaterPositions && pages.count - 1 - index <= margin)
    }
}
