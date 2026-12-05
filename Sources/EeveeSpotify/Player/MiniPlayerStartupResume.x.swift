import EeveeSpotifyC
import Foundation
import Orion
import ObjectiveC.runtime
import QuartzCore
import UIKit

enum MiniPlayerStartupResume {
    // The playback service and the bar hook were verified on this Spotify build.
    private static let supportedBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "920002054"
    private static let launchWindow: TimeInterval = 6
    private static let startedAt = ProcessInfo.processInfo.systemUptime
    private static weak var player: NSObject?
    private static weak var bar: UIView?
    private static weak var temporarilyRevealedView: UIView?
    private static weak var playTarget: UIButton?
    private static var originalTransform: CGAffineTransform?
    private static var appliedTransform: CGAffineTransform?
    private static var changingVisibility = false
    private static var observesNativeVisibility = false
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
        guard withinLaunchWindow, let bar, let window = bar.window else {
            finish(restoreHidden: true)
            return
        }
        guard UIApplication.shared.applicationState == .active,
              window.rootViewController?.presentedViewController == nil else {
            if temporarilyRevealedView != nil { finish(restoreHidden: true) }
            if !finished { scheduleSample() }
            return
        }

        if temporarilyRevealedView == nil {
            if isVisible(bar, in: window) {
                finish(restoreHidden: false)
                return
            }
            if canResume, let player, EeveeCanRequestNativeResume(player) {
                revealNativeBar(bar, in: window)
            }
        } else if !canResume {
            playTarget?.removeFromSuperview()
        }
        scheduleSample()
    }

    private static func scheduleSample() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            sampleBar()
        }
    }

    private static func revealNativeBar(_ bar: UIView, in window: UIWindow) {
        guard let wrapper = hiddenBarWrapper(for: bar), bar.transform == .identity else { return }
        let rect = bar.convert(bar.bounds, to: window)
        guard rect.width >= 200, (35...100).contains(rect.height), rect.midY > window.bounds.midY,
              rect.midX >= window.bounds.minX, rect.midX <= window.bounds.maxX else { return }

        var offset: CGFloat = 0
        if rect.maxY > window.safeAreaLayoutGuide.layoutFrame.maxY {
            guard let top = tabBarTop(in: window) else { return }
            offset = top - 4 - rect.maxY
            guard offset < 0, offset >= -2 * rect.height - 100 else { return }
        }
        guard observeNativeVisibility(of: wrapper) else { return }

        UIView.performWithoutAnimation {
            temporarilyRevealedView = wrapper
            if offset != 0 {
                originalTransform = bar.transform
                let transform = CGAffineTransform(translationX: 0, y: offset)
                appliedTransform = transform
                bar.transform = transform
            }
            changingVisibility = true
            wrapper.isHidden = false
            changingVisibility = false
        }

        guard isVisible(bar, in: window, usePresentation: false) else {
            finish(restoreHidden: true)
            return
        }

        if let play = originalPlayView(in: bar) {
            let target = UIButton(type: .custom)
            target.isAccessibilityElement = false
            target.translatesAutoresizingMaskIntoConstraints = false
            target.addAction(UIAction { _ in requestResume() }, for: .touchUpInside)
            play.addSubview(target)
            NSLayoutConstraint.activate([
                target.leadingAnchor.constraint(equalTo: play.leadingAnchor),
                target.trailingAnchor.constraint(equalTo: play.trailingAnchor),
                target.topAnchor.constraint(equalTo: play.topAnchor),
                target.bottomAnchor.constraint(equalTo: play.bottomAnchor)
            ])
            playTarget = target
        }
        writeDebugLog("[MiniPlayerStartup] original_bar_shown_early")
    }

    private static func hiddenBarWrapper(for bar: UIView) -> UIView? {
        var ancestor = bar.superview
        while let view = ancestor, !(view is UIWindow) {
            if view.isHidden {
                return String(describing: type(of: view)) == "TouchPassthroughView" ? view : nil
            }
            ancestor = view.superview
        }
        return nil
    }

    private static func tabBarTop(in window: UIWindow) -> CGFloat? {
        if #available(iOS 26.0, *), let stock = GlassTabBar.stock, stock.window === window {
            return stock.convert(stock.bounds, to: window).minY - GlassTabBar.extraHeight
        }
        let nativeClass = NSClassFromString("_TtC23NavigationUI_TabBarImpl10TabBarView")
        return findView(in: window) { view in
            guard !view.isHidden else { return false }
            return view is UITabBar || nativeClass.map { view.isKind(of: $0) } == true
        }.map { $0.convert($0.bounds, to: window).minY }
    }

    private static func originalPlayView(in bar: UIView) -> UIView? {
        findView(in: bar) { view in
            guard !view.isHidden, view.isUserInteractionEnabled, !view.bounds.isEmpty else { return false }
            let name = NSStringFromClass(type(of: view))
            return view.accessibilityIdentifier == "now-playing-bar-play-button"
                || name == "SPTNowPlayingPlayButton" || name == "SPTNowPlayingPlayButtonV2"
        }
    }

    private static func findView(in view: UIView, matching predicate: (UIView) -> Bool) -> UIView? {
        if predicate(view) { return view }
        for child in view.subviews {
            if let match = findView(in: child, matching: predicate) { return match }
        }
        return nil
    }

    private static func isVisible(_ view: UIView, in window: UIWindow, usePresentation: Bool = true) -> Bool {
        func rect(_ ancestor: UIView) -> CGRect {
            if usePresentation, let layer = ancestor.layer.presentation(), let root = window.layer.presentation() {
                return layer.convert(layer.bounds, to: root)
            }
            return ancestor.convert(ancestor.bounds, to: window)
        }
        var visibleRect = window.bounds.intersection(rect(view))
        var ancestor: UIView? = view
        while let current = ancestor {
            let layer = (usePresentation ? current.layer.presentation() : nil) ?? current.layer
            if current.isHidden || layer.isHidden || layer.opacity < 0.01 { return false }
            if current !== view && current.clipsToBounds {
                visibleRect = visibleRect.intersection(rect(current))
            }
            if visibleRect.isEmpty { return false }
            ancestor = current.superview
        }
        return true
    }

    private static func observeNativeVisibility(of view: UIView) -> Bool {
        guard !observesNativeVisibility else { return true }
        let cls: AnyClass = type(of: view)
        let selector = #selector(setter: UIView.isHidden)
        guard let method = class_getInstanceMethod(cls, selector),
              let encoding = method_getTypeEncoding(method) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let replacement = imp_implementationWithBlock({ (target: UIView, hidden: Bool) in
            if Thread.isMainThread, !changingVisibility, target === temporarilyRevealedView {
                finish(restoreHidden: false)
            }
            original(target, selector, hidden)
        } as @convention(block) (UIView, Bool) -> Void)
        if !class_addMethod(cls, selector, replacement, encoding) {
            class_replaceMethod(cls, selector, replacement, encoding)
        }
        observesNativeVisibility = true
        return true
    }

    private static func requestResume() {
        guard !finished, withinLaunchWindow, canResume, let player,
              UIApplication.shared.applicationState == .active else { return }
        canResume = false
        playTarget?.removeFromSuperview()
        _ = EeveeRequestNativeResume(player)
    }

    private static func finish(restoreHidden: Bool) {
        finished = true
        let view = temporarilyRevealedView
        temporarilyRevealedView = nil
        playTarget?.removeFromSuperview()
        UIView.performWithoutAnimation {
            if let bar, let originalTransform, let appliedTransform, bar.transform == appliedTransform {
                bar.transform = originalTransform
            }
            if restoreHidden { view?.isHidden = true }
        }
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
