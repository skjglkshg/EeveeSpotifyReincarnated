import Foundation
import Orion
import UIKit

enum MiniPlayerStartupDiagnostics {
    private static let lock = NSLock()
    private static let startedAt = ProcessInfo.processInfo.systemUptime
    private static var recorded = Set<String>()

    static func activate() {
        guard UserDefaults.debugLoggingEnabled else { return }
        mark("diagnostic_hooks_starting")
        if NSClassFromString(MiniPlayerStartupBarHook.targetName) != nil {
            MiniPlayerStartupGroup().activate()
        } else {
            mark("bar_class_unavailable")
        }
    }

    static func observePlayerState(_ state: AnyObject) {
        guard UserDefaults.debugLoggingEnabled else { return }
        mark("first_player_state_callback")
        guard state.responds(to: Selector(("track"))),
              let track = state.perform(Selector(("track")))?.takeUnretainedValue() as? NSObject,
              track.responds(to: Selector(("trackTitle"))) else { return }
        mark("first_track_available")
    }

    fileprivate static func mark(_ event: String) {
        guard UserDefaults.debugLoggingEnabled else { return }
        let start = startedAt
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        guard elapsed <= 30 else { return }

        lock.lock()
        defer { lock.unlock() }
        guard recorded.insert(event).inserted else { return }
        let milliseconds = Int((elapsed * 1000).rounded())
        writeDebugLog("[MiniPlayerStartup] +\(milliseconds) ms \(event)")
    }
}

struct MiniPlayerStartupGroup: HookGroup {}

class MiniPlayerStartupBarHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStartupGroup
    static let targetName = "_TtC18NowPlaying_BarImpl27NowPlayingBarViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let view = target.viewIfLoaded, view.window != nil, !view.bounds.isEmpty else { return }
        MiniPlayerStartupDiagnostics.mark("first_bar_layout_in_window")
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        MiniPlayerStartupDiagnostics.mark("bar_view_did_appear")
    }
}
