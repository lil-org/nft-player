import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class PlayerWebViewPrewarmer<View> {
    private var timer: Timer?
    private var prepared: View?
    private var scheduled = false

    func schedule(_ make: @escaping @MainActor () -> View?) {
        guard !scheduled else { return }
        scheduled = true
        let timer = Timer(timeInterval: 1.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
#if os(macOS)
                let active = NSApplication.shared.isActive
#else
                let active = UIApplication.shared.applicationState == .active
#endif
                guard active else {
                    self.scheduled = false
                    return
                }
                self.prepared = make()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    func take() -> View? {
        timer?.invalidate()
        timer = nil
        defer { prepared = nil }
        return prepared
    }
}
