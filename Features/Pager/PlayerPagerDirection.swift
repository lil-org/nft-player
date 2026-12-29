import PlayerMediaCache
import PlayerPlayback
import UIKit

extension PlayerPagerDirection {
    init(from source: PlayerPagePosition, to target: PlayerPagePosition) {
        self = target.position < source.position ? .back : .forward
    }

    var pageDirection: UIPageViewController.NavigationDirection {
        self == .back ? .reverse : .forward
    }

    var prefetchDirection: DownloadableMediaCache.PrefetchDirection {
        self == .back ? .backward : .forward
    }
}
