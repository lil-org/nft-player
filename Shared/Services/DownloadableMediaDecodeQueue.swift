nonisolated struct DownloadableMediaDecodeQueue {
    private struct Keys {
        private struct Link {
            var previous: String?
            var next: String?
            let order: Int
        }

        private var links = [String: Link]()
        private(set) var first: String?
        private var last: String?

        func contains(_ key: String) -> Bool { links[key] != nil }
        func next(after key: String) -> String? { links[key]?.next }

        func earlier(_ lhs: String?, _ rhs: String?) -> String? {
            guard let lhs, let left = links[lhs] else { return rhs }
            guard let rhs, let right = links[rhs] else { return lhs }
            return left.order < right.order ? lhs : rhs
        }

        mutating func append(_ key: String) {
            let order = last.flatMap { links[$0]?.order } ?? 0
            links[key] = Link(previous: last, next: nil, order: order + 1)
            if let last { links[last]?.next = key } else { first = key }
            last = key
        }

        mutating func prepend(_ key: String) {
            let order = first.flatMap { links[$0]?.order } ?? 0
            links[key] = Link(previous: nil, next: first, order: order - 1)
            if let first { links[first]?.previous = key } else { last = key }
            first = key
        }

        @discardableResult
        mutating func remove(_ key: String) -> Bool {
            guard let link = links.removeValue(forKey: key) else { return false }
            if let previous = link.previous { links[previous]?.next = link.next } else { first = link.next }
            if let next = link.next { links[next]?.previous = link.previous } else { last = link.previous }
            return true
        }
    }

    private var demand = Keys()
    private var prefetch = Keys()
    private var foregroundCursor: String?
    private var blockedKey: String?

    func contains(_ key: String) -> Bool {
        demand.contains(key) || prefetch.contains(key)
    }

    mutating func enqueue(_ key: String, hasDemand: Bool) {
        if hasDemand {
            guard !demand.contains(key) else { return }
            prefetch.remove(key)
            demand.append(key)
            if foregroundCursor == nil { foregroundCursor = key }
        } else if demand.contains(key) {
            remove(key)
            prefetch.prepend(key)
        } else if !prefetch.contains(key) {
            prefetch.append(key)
        }
    }

    mutating func foregroundDemandAdded(forKey key: String) {
        guard key != blockedKey, demand.contains(key) else { return }
        foregroundCursor = demand.earlier(foregroundCursor, key)
    }

    mutating func remove(_ key: String) {
        if foregroundCursor == key { foregroundCursor = demand.next(after: key) }
        if blockedKey == key { blockedKey = nil }
        if !demand.remove(key) { prefetch.remove(key) }
    }

    mutating func promote(_ key: String) {
        guard prefetch.first != key, prefetch.remove(key) else { return }
        prefetch.prepend(key)
    }

    mutating func prioritize(_ preferredKeys: [String]) {
        guard prefetch.first != nil else { return }
        let selected = preferredKeys.filter { prefetch.remove($0) }
        for key in selected.reversed() {
            prefetch.prepend(key)
        }
    }

    mutating func popNext(
        foregroundKey: String?,
        runningPrefetchKey: String?,
        hasForegroundDemand: (String) -> Bool
    ) -> (key: String, isForeground: Bool)? {
        // An invalidated prefetch can still occupy the decoder while its replacement waits.
        if let blockedKey, blockedKey != runningPrefetchKey {
            foregroundCursor = demand.earlier(foregroundCursor, blockedKey)
            self.blockedKey = nil
        }
        while let key = foregroundCursor {
            if key == runningPrefetchKey {
                blockedKey = key
            } else if hasForegroundDemand(key) {
                break
            }
            foregroundCursor = demand.next(after: key)
        }
        var candidate = foregroundCursor
        if let foregroundKey, foregroundKey != runningPrefetchKey {
            if demand.contains(foregroundKey) {
                candidate = demand.earlier(candidate, foregroundKey)
            } else if candidate == nil, prefetch.contains(foregroundKey) {
                candidate = foregroundKey
            }
        }
        guard candidate != nil || runningPrefetchKey == nil,
              let key = candidate ?? demand.first ?? prefetch.first else { return nil }
        remove(key)
        return (key, candidate != nil)
    }
}
