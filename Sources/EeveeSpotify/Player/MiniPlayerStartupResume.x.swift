import EeveeSpotifyC
import Foundation
import Orion
import QuartzCore
import UIKit

enum MiniPlayerStartupResume {
    // The playback service and the bar hook were verified on this Spotify build.
    private static let supportedBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "920002054"
    private static let launchWindow: TimeInterval = 6
    private static let startedAt = ProcessInfo.processInfo.systemUptime
    private static weak var player: NSObject?
    private static weak var bar: UIView?
    private static weak var button: UIButton?
    private static var canResume = false
    private static var samplingStarted = false
    private static var finished = false

    static func activate() {
        guard supportedBuild, NSClassFromString(MiniPlayerStartupBarHook.targetName) != nil else { return }
        _ = startedAt
        MiniPlayerStartupResumeGroup().activate()
    }

    static func observeNativePlayer(_ observable: AnyObject) {
        guard supportedBuild, let nativePlayer = observable as? NSObject else { return }
        DispatchQueue.main.async {
            player = nativePlayer
        }
    }

    static func observePlayerState(_ state: AnyObject) {
        guard supportedBuild, withinLaunchWindow else { return }
        let allowed = (state as? NSObject).map(permitsResume(_:)) ?? false
        DispatchQueue.main.async {
            canResume = allowed
        }
    }

    private static var withinLaunchWindow: Bool {
        ProcessInfo.processInfo.systemUptime - startedAt < launchWindow
    }

    private static func permitsResume(_ state: NSObject) -> Bool {
        let trackSelector = Selector(("track"))
        let titleSelector = Selector(("trackTitle"))
        let pausedSelector = Selector(("isPaused"))
        let loadingSelector = Selector(("isLoading"))
        guard state.responds(to: trackSelector),
              let track = state.perform(trackSelector)?.takeUnretainedValue() as? NSObject,
              track.responds(to: titleSelector),
              let title = track.perform(titleSelector)?.takeUnretainedValue() as? String, !title.isEmpty,
              state.responds(to: pausedSelector), state.responds(to: loadingSelector),
              (state.value(forKey: "isPaused") as? NSNumber)?.boolValue == true,
              (state.value(forKey: "isLoading") as? NSNumber)?.boolValue == false else { return false }

        return allowsResume(state, key: "restrictions") && allowsResume(state, key: "contextRestrictions")
    }

    private static func allowsResume(_ state: NSObject, key: String) -> Bool {
        let selector = Selector(key)
        let reasonsSelector = Selector(("disallowResumingReasons"))
        guard state.responds(to: selector),
              let restrictions = state.perform(selector)?.takeUnretainedValue() as? NSObject,
              restrictions.responds(to: reasonsSelector),
              let reasons = restrictions.perform(reasonsSelector)?.takeUnretainedValue() as? NSSet else { return false }
        return reasons.count == 0
    }

    fileprivate static func observeBar(_ view: UIView) {
        guard !finished, withinLaunchWindow else { return }
        bar = view
        guard !samplingStarted else { return }
        samplingStarted = true
        sampleBar()
    }

    private static func sampleBar() {
        guard !finished else { return }
        guard withinLaunchWindow else {
            finish()
            return
        }

        if let bar, let window = bar.window, isVisible(bar, in: window) {
            finish()
            return
        }

        if let bar, let window = bar.window, canOfferResume(in: window) {
            if button?.superview !== window {
                showButton(in: window)
            }
        } else {
            button?.removeFromSuperview()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            sampleBar()
        }
    }

    private static func isVisible(_ view: UIView, in window: UIWindow) -> Bool {
        var visibleRect = window.bounds.intersection(renderedRect(of: view, in: window))
        var ancestor: UIView? = view
        while let current = ancestor {
            let layer = current.layer.presentation() ?? current.layer
            if current.isHidden || layer.isHidden || layer.opacity < 0.01 { return false }
            if current !== view && current.clipsToBounds {
                visibleRect = visibleRect.intersection(renderedRect(of: current, in: window))
            }
            if visibleRect.isEmpty { return false }
            ancestor = current.superview
        }
        return true
    }

    private static func renderedRect(of view: UIView, in window: UIWindow) -> CGRect {
        if let layer = view.layer.presentation(), let root = window.layer.presentation() {
            return layer.convert(layer.bounds, to: root)
        }
        return view.convert(view.bounds, to: window)
    }

    private static func canOfferResume(in window: UIWindow) -> Bool {
        guard canResume, UIApplication.shared.applicationState == .active,
              window.rootViewController?.presentedViewController == nil,
              let player else { return false }
        return EeveeCanRequestNativeResume(player)
    }

    private static func showButton(in window: UIWindow) {
        button?.removeFromSuperview()
        let resumeButton = UIButton(type: .system)
        let isJapanese = Locale.preferredLanguages.first?.hasPrefix("ja") == true
        resumeButton.setTitle(isJapanese ? "再生を再開" : "Resume playback", for: .normal)
        resumeButton.setTitleColor(.white, for: .normal)
        resumeButton.backgroundColor = UIColor(white: 0.18, alpha: 1)
        resumeButton.layer.cornerRadius = 10
        resumeButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        resumeButton.translatesAutoresizingMaskIntoConstraints = false
        resumeButton.addAction(UIAction { [weak window] _ in
            if let window { requestResume(in: window) }
        }, for: .touchUpInside)
        window.addSubview(resumeButton)
        let safeArea = window.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            resumeButton.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor, constant: -16),
            resumeButton.leadingAnchor.constraint(greaterThanOrEqualTo: safeArea.leadingAnchor, constant: 16),
            resumeButton.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor, constant: -72),
            resumeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        button = resumeButton
    }

    private static func requestResume(in window: UIWindow) {
        guard !finished, withinLaunchWindow, button?.superview === window,
              let bar, bar.window === window, !isVisible(bar, in: window),
              canOfferResume(in: window), let player else { return }
        finish()
        _ = EeveeRequestNativeResume(player)
    }

    private static func finish() {
        finished = true
        button?.removeFromSuperview()
    }
}

struct MiniPlayerStartupResumeGroup: HookGroup {}

class MiniPlayerStartupBarHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStartupResumeGroup
    static let targetName = "_TtC18NowPlaying_BarImpl27NowPlayingBarViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let view = target.viewIfLoaded, view.window != nil, !view.bounds.isEmpty else { return }
        MiniPlayerStartupResume.observeBar(view)
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        if let view = target.viewIfLoaded {
            MiniPlayerStartupResume.observeBar(view)
        }
    }
}
