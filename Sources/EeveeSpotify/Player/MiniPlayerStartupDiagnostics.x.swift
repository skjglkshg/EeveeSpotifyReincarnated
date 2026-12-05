import Foundation
import Orion
import UIKit
import QuartzCore
import ObjectiveC.runtime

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
        if let title = track.perform(Selector(("trackTitle")))?.takeUnretainedValue() as? String,
           !title.isEmpty {
            mark("first_player_track_title_available")
            recordResumeState(state)
        }
    }

    private static func recordResumeState(_ state: AnyObject) {
        guard ProcessInfo.processInfo.systemUptime - startedAt <= 6,
              let playerState = state as? NSObject else { return }

        func flag(_ key: String) -> String {
            guard playerState.responds(to: Selector(key)),
                  let number = playerState.value(forKey: key) as? NSNumber else { return "unknown" }
            return number.boolValue ? "yes" : "no"
        }

        func blockedReasons(_ key: String) -> String {
            let selector = Selector(key)
            let reasonsSelector = Selector(("disallowResumingReasons"))
            guard playerState.responds(to: selector),
                  let restrictions = playerState.perform(selector)?.takeUnretainedValue() as? NSObject,
                  restrictions.responds(to: reasonsSelector),
                  let reasons = restrictions.perform(reasonsSelector)?.takeUnretainedValue() as? NSSet else {
                return "unknown"
            }
            return String(reasons.count)
        }

        let paused = flag("isPaused")
        let playing = flag("isPlaying")
        let loading = flag("isLoading")
        let buffering = flag("isBuffering")
        let trackBlocks = blockedReasons("restrictions")
        let contextBlocks = blockedReasons("contextRestrictions")
        mark("resume_state paused=\(paused) playing=\(playing) loading=\(loading) " +
             "buffering=\(buffering) track_resume_blocks=\(trackBlocks) context_resume_blocks=\(contextBlocks)")

        let canRequestResume = paused == "yes" && loading == "no"
            && trackBlocks == "0" && contextBlocks == "0"
        let playbackStarted = paused == "no" && playing == "yes" && buffering == "no"
        DispatchQueue.main.async {
            MiniPlayerEarlyResume.update(canRequestResume: canRequestResume, playbackStarted: playbackStarted)
        }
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
        MiniPlayerVisibilityProbe.observe(view)
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        MiniPlayerStartupDiagnostics.mark("bar_view_did_appear")
        if let view = target.viewIfLoaded {
            MiniPlayerVisibilityProbe.observe(view)
        }
    }
}

private enum MiniPlayerVisibilityProbe {
    private static weak var barView: UIView?
    private static var started = false

    static func observe(_ view: UIView) {
        guard UserDefaults.debugLoggingEnabled else { return }
        barView = view
        guard !started else { return }
        started = true
        sample(until: ProcessInfo.processInfo.systemUptime + 6)
    }

    private static func sample(until deadline: TimeInterval) {
        guard UserDefaults.debugLoggingEnabled,
              ProcessInfo.processInfo.systemUptime < deadline else {
            MiniPlayerEarlyResume.stop()
            return
        }
        if let barView {
            let status = visibility(of: barView)
            MiniPlayerStartupDiagnostics.mark("bar_visibility " + status)
            if status == "in_window_bounds" {
                MiniPlayerEarlyResume.stop()
            } else {
                MiniPlayerEarlyResume.refresh(in: barView)
            }
            if containsTextLabel(in: barView) {
                MiniPlayerStartupDiagnostics.mark("first_bar_nonempty_label")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            sample(until: deadline)
        }
    }

    private static func visibility(of view: UIView) -> String {
        guard let window = view.window else { return "detached" }

        var ancestor: UIView? = view
        var clippedRect = renderedRect(of: view, in: window)
        while let current = ancestor {
            let layer = current.layer.presentation() ?? current.layer
            let name = current === view ? "bar" : String(describing: type(of: current))
            if current.isHidden || layer.isHidden {
                if current !== view, name == "TouchPassthroughView", current.isHidden {
                    MiniPlayerRevealTrace.watch(current)
                }
                return "hidden_by=\(name)"
            }
            if layer.opacity < 0.01 { return "transparent_at=\(name)" }
            if current !== view && current.clipsToBounds {
                clippedRect = clippedRect.intersection(renderedRect(of: current, in: window))
                if clippedRect.isEmpty { return "clipped_by=\(name)" }
            }
            ancestor = current.superview
        }

        let visibleRect = window.bounds.intersection(clippedRect)
        return visibleRect.isEmpty ? "outside_window" : "in_window_bounds"
    }

    private static func renderedRect(of view: UIView, in window: UIWindow) -> CGRect {
        if let layer = view.layer.presentation(), let root = window.layer.presentation() {
            return layer.convert(layer.bounds, to: root)
        }
        return view.convert(view.bounds, to: window)
    }

    private static func containsTextLabel(in view: UIView) -> Bool {
        if let label = view as? UILabel, let text = label.text, !text.isEmpty { return true }
        return view.subviews.contains(where: containsTextLabel(in:))
    }
}

private enum MiniPlayerRevealTrace {
    private static weak var watchedView: UIView?
    private static var installed = false
    private static var captured = false

    static func watch(_ view: UIView) {
        guard Thread.isMainThread, !captured else { return }
        if installed {
            watchedView = view
            return
        }

        let cls: AnyClass = type(of: view)
        let selector = #selector(setter: UIView.isHidden)
        guard let method = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(method) else { return }

        // Install on this concrete class, even if UIView owns the inherited setter.
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let traced: @convention(block) (UIView, Bool) -> Void = { target, hidden in
            let trace = Thread.isMainThread && !hidden && target === watchedView
                && target.isHidden && !captured && UserDefaults.debugLoggingEnabled
            if trace { captured = true }
            original(target, selector, hidden)
            if trace {
                let stack = Thread.callStackSymbols.dropFirst(2).prefix(24).joined(separator: " | ")
                MiniPlayerStartupDiagnostics.mark("bar_reveal_setter_stack " + stack)
            }
        }

        let replacement = imp_implementationWithBlock(traced)
        if !class_addMethod(cls, selector, replacement, encoding) {
            class_replaceMethod(cls, selector, replacement, encoding)
        }

        watchedView = view
        installed = true
        MiniPlayerStartupDiagnostics.mark("bar_reveal_trace_armed")
    }
}

private enum MiniPlayerEarlyResume {
    private static var canRequestResume = false
    private static var ended = false
    private static var sent = false
    private static weak var bar: UIView?
    private static weak var quickButton: UIButton?

    static func update(canRequestResume: Bool, playbackStarted: Bool) {
        self.canRequestResume = canRequestResume
        if sent && playbackStarted {
            MiniPlayerStartupDiagnostics.mark("early_resume_playback_confirmed")
        }
    }

    static func stop() {
        ended = true
        quickButton?.removeFromSuperview()
    }

    static func refresh(in barView: UIView) {
        guard !ended, !sent, canRequestResume,
              UIApplication.shared.applicationState == .active,
              let window = barView.window,
              window.rootViewController?.presentedViewController == nil else {
            quickButton?.removeFromSuperview()
            return
        }
        if quickButton?.superview === window { return }
        quickButton?.removeFromSuperview()
        guard nativeResumeControl(in: barView) != nil else {
            MiniPlayerStartupDiagnostics.mark("early_resume_native_control_unavailable")
            return
        }

        bar = barView
        let isJapanese = Locale.preferredLanguages.first?.hasPrefix("ja") == true
        let button = UIButton(type: .system)
        button.setTitle(isJapanese ? "再生を再開" : "Resume playback", for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor(white: 0.18, alpha: 1)
        button.layer.cornerRadius = 10
        button.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addAction(UIAction { [weak window] _ in
            if let window { requestResume(in: window) }
        }, for: .touchUpInside)
        window.addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: window.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            button.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -72),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        quickButton = button
        MiniPlayerStartupDiagnostics.mark("early_resume_button_shown")
    }

    private static func requestResume(in window: UIWindow) {
        guard !ended, !sent, canRequestResume,
              UIApplication.shared.applicationState == .active,
              quickButton?.superview === window, let bar, bar.window === window,
              let (control, event) = nativeResumeControl(in: bar) else { return }
        sent = true
        quickButton?.removeFromSuperview()
        MiniPlayerStartupDiagnostics.mark("early_resume_native_action_sent")
        control.sendActions(for: event)
    }

    private static func nativeResumeControl(in root: UIView) -> (UIControl, UIControl.Event)? {
        if let control = root as? UIControl, control.isEnabled, !control.isHidden {
            let className = NSStringFromClass(type(of: control))
            let isPlayButton = control.accessibilityIdentifier == "now-playing-bar-play-button"
                || className == "SPTNowPlayingPlayButton" || className == "SPTNowPlayingPlayButtonV2"
            if isPlayButton {
                if control.responds(to: Selector(("isPlaying"))),
                   (control.value(forKey: "isPlaying") as? NSNumber)?.boolValue == true {
                    return nil
                }
                if control.allControlEvents.contains(.touchUpInside) { return (control, .touchUpInside) }
                if control.allControlEvents.contains(.primaryActionTriggered) { return (control, .primaryActionTriggered) }
            }
        }
        for child in root.subviews {
            if let match = nativeResumeControl(in: child) { return match }
        }
        return nil
    }
}
