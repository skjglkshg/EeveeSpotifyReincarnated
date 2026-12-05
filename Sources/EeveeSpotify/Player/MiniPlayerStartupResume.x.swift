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
    private static weak var controller: UIViewController?
    private static weak var bar: UIView?
    private static weak var temporarilyRevealedView: UIView?
    private static weak var playTarget: UIButton?
    private static weak var backdrop: MiniPlayerStartupBackdrop?
    private static var displayLink: CADisplayLink?
    private static var appliedTransform: CGAffineTransform?
    private static var changingVisibility = false
    private static var observesNativeVisibility = false
    private static var nativeWantsHidden = true
    private static var nativeLayoutReadyLastFrame = false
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

    fileprivate static func observeBar(_ owner: UIViewController, view: UIView) {
        guard !finished, withinLaunchWindow, temporarilyRevealedView == nil else { return }
        controller = owner
        bar = view
        guard !samplingStarted else { return }
        samplingStarted = true
        sampleBar()
    }

    fileprivate static func sampleBar() {
        guard !finished else { return }
        guard let bar, let window = bar.window else {
            finish()
            return
        }
        if !withinLaunchWindow {
            guard temporarilyRevealedView != nil else {
                finish()
                return
            }
            stopDisplayLink()
            playTarget?.removeFromSuperview()
            removeBackdrop(fade: true)
        }
        guard UIApplication.shared.applicationState == .active,
              window.rootViewController?.presentedViewController == nil else {
            removeBackdrop(fade: false)
            if displayLink == nil { scheduleSample() }
            return
        }

        if temporarilyRevealedView == nil {
            if isVisible(bar, in: window) {
                finish()
                return
            }
            if canResume, let player, EeveeCanRequestNativeResume(player) {
                revealNativeBar(bar, in: window)
            }
        } else {
            updateRevealedBar(bar, in: window)
        }
        if !finished, displayLink == nil { scheduleSample() }
    }

    private static func scheduleSample() {
        let interval = withinLaunchWindow ? 50 : 250
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(interval)) {
            sampleBar()
        }
    }

    private static func revealNativeBar(_ bar: UIView, in window: UIWindow) {
        guard let wrapper = hiddenBarWrapper(for: bar), bar.transform == .identity,
              let tabs = tabBar(in: window), let top = tabBarTop(tabs, in: window, readyOnly: true),
              let rect = naturalRect(bar, in: window, presented: false),
              let frame = startupFrame(rect, above: top),
              observeNativeVisibility(of: wrapper) else { return }
        guard rect.width >= 200, (35...100).contains(rect.height), rect.midY > window.bounds.midY,
              rect.midX >= window.bounds.minX, rect.midX <= window.bounds.maxX else { return }

        UIView.performWithoutAnimation {
            setTranslation(frame.minY - rect.minY, on: bar, in: window)
            guard prepareGlass(for: bar) else {
                restoreTranslation()
                return
            }
            layoutBackdrop(for: bar, above: tabs, in: window)
            temporarilyRevealedView = wrapper
            nativeWantsHidden = true
            changingVisibility = true
            wrapper.isHidden = false
            changingVisibility = false
        }

        guard temporarilyRevealedView != nil else { return }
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
        let ticker = MiniPlayerStartupTicker()
        let link = CADisplayLink(target: ticker, selector: #selector(MiniPlayerStartupTicker.tick))
        displayLink = link
        link.add(to: .main, forMode: .common)
        writeDebugLog("[MiniPlayerStartup] original_bar_shown_early")
    }

    private static func prepareGlass(for bar: UIView) -> Bool {
        guard #available(iOS 26.0, *), LiquidGlass.launchOptions.enabled,
              LiquidGlass.launchOptions.nowPlayingBar else { return true }
        guard let container = controller?.parent,
              NSStringFromClass(type(of: container)).contains("NowPlayingBarContainer") else { return false }
        return GlassNowPlayingBar.prepareForStartup(bar, in: container)
    }

    private static func updateRevealedBar(_ bar: UIView, in window: UIWindow) {
        if !canResume { playTarget?.removeFromSuperview() }
        guard let wrapper = temporarilyRevealedView, bar.isDescendant(of: wrapper) else {
            finish()
            return
        }
        guard let tabs = tabBar(in: window), let top = tabBarTop(tabs, in: window),
              let presented = naturalRect(bar, in: window, presented: true),
              let model = naturalRect(bar, in: window, presented: false),
              let frame = startupFrame(presented, above: top) else {
            nativeLayoutReadyLastFrame = false
            return
        }
        // Spotify can skip the visibility setter when the wrapper is already visible.
        // In that case, give its startup animation time to finish and use the settled geometry.
        let nativeLayoutReady = (!nativeWantsHidden || !withinLaunchWindow)
            && abs(presented.maxY - model.maxY) <= 2 && presented.maxY <= top + 8
            && window.bounds.insetBy(dx: -2, dy: 0).contains(presented)
        if nativeLayoutReady, nativeLayoutReadyLastFrame {
            finish(handedOff: true)
            return
        }
        nativeLayoutReadyLastFrame = nativeLayoutReady

        UIView.performWithoutAnimation {
            setTranslation(frame.minY - presented.minY, on: bar, in: window)
            _ = prepareGlass(for: bar)
            if withinLaunchWindow { layoutBackdrop(for: bar, above: tabs, in: window) }
        }
    }

    private static func startupFrame(_ rect: CGRect, above tabTop: CGFloat) -> CGRect? {
        let offset = min(0, tabTop - 4 - rect.maxY)
        guard rect.height > 0, offset >= -2 * rect.height - 100 else { return nil }
        return rect.offsetBy(dx: 0, dy: offset)
    }

    private static func naturalRect(_ bar: UIView, in window: UIWindow, presented: Bool) -> CGRect? {
        guard let modelParent = bar.layer.superlayer else { return nil }
        func convert(_ source: CALayer, parent: CALayer, root: CALayer) -> CGRect {
            let rect = source.convert(source.bounds, to: parent)
                .offsetBy(dx: 0, dy: -source.affineTransform().ty)
            return parent.convert(rect, to: root)
        }
        if presented, let layer = bar.layer.presentation(), let parent = layer.superlayer,
           let root = window.layer.presentation() {
            return convert(layer, parent: parent, root: root)
        }
        return convert(bar.layer, parent: modelParent, root: window.layer)
    }

    private static func setTranslation(_ offset: CGFloat, on bar: UIView, in window: UIWindow) {
        guard let parent = bar.superview else { return }
        let origin = window.convert(CGPoint.zero, to: parent)
        let end = window.convert(CGPoint(x: 0, y: offset), to: parent)
        let translation = CGAffineTransform(translationX: 0, y: end.y - origin.y)
        if bar.transform != translation { bar.transform = translation }
        appliedTransform = translation
    }

    private static func restoreTranslation() {
        if let bar, let appliedTransform, bar.transform == appliedTransform {
            bar.transform = .identity
        }
        appliedTransform = nil
    }

    private static func layoutBackdrop(for bar: UIView, above tabs: UIView, in window: UIWindow) {
        let body = bar.convert(bar.bounds, to: window)
        let card: CGRect
        if #available(iOS 26.0, *), let glassCard = GlassNowPlayingBar.startupCardFrame(in: bar, window: window) {
            card = glassCard
        } else {
            card = body
        }
        var bottom = tabs.convert(tabs.bounds, to: window).minY
        if #available(iOS 26.0, *), tabs === GlassTabBar.stock {
            bottom -= GlassTabBar.extraHeight
        }
        let top = max(window.bounds.minY, card.minY - card.height * 0.9)
        guard bottom > top, !card.isEmpty else { return }

        let shade: MiniPlayerStartupBackdrop
        if let backdrop, backdrop.superview === window {
            shade = backdrop
        } else {
            backdrop?.removeFromSuperview()
            shade = MiniPlayerStartupBackdrop(frame: .zero)
            window.addSubview(shade)
            backdrop = shade
        }
        // The window overlay dims the content even when the bar and page share an ancestor.
        // Its cutout leaves the live glass card and its controls unobscured.
        let frame = CGRect(x: window.bounds.minX, y: top, width: window.bounds.width, height: bottom - top)
        shade.update(frame: frame, cutout: card.offsetBy(dx: -frame.minX, dy: -frame.minY))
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

    private static func tabBar(in window: UIWindow) -> UIView? {
        if #available(iOS 26.0, *), let stock = GlassTabBar.stock, stock.window === window {
            return stock
        }
        let nativeClass = NSClassFromString("_TtC23NavigationUI_TabBarImpl10TabBarView")
        return findView(in: window) { view in
            guard !view.isHidden else { return false }
            return view is UITabBar || nativeClass.map { view.isKind(of: $0) } == true
        }
    }

    private static func tabBarTop(_ tabs: UIView, in window: UIWindow, readyOnly: Bool = false) -> CGFloat? {
        if readyOnly, #available(iOS 26.0, *), LiquidGlass.launchOptions.enabled, LiquidGlass.launchOptions.tabBar,
           NSClassFromString(GlassTabBarViewHook.targetName) != nil {
            guard tabs === GlassTabBar.stock,
                  let glass = tabs.subviews.first(where: { $0 is UITabBar && !$0.isHidden }),
                  (glass.layer.presentation()?.opacity ?? Float(glass.alpha)) >= 0.95 else { return nil }
        }
        // The glass styling already lifts the card by GlassTabBar.extraHeight.
        return tabs.convert(tabs.bounds, to: window).minY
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
                if nativeWantsHidden && !hidden {
                    writeDebugLog("[MiniPlayerStartup] native_bar_reveal_requested")
                }
                nativeWantsHidden = hidden
                if hidden {
                    if withinLaunchWindow { return }
                    finish()
                }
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

    private static func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private static func removeBackdrop(fade: Bool) {
        guard let shade = backdrop else { return }
        backdrop = nil
        if fade {
            UIView.animate(withDuration: 0.15, animations: { shade.alpha = 0 }) { _ in
                shade.removeFromSuperview()
            }
        } else {
            shade.removeFromSuperview()
        }
    }

    private static func finish(handedOff: Bool = false, restoreHidden: Bool = false) {
        finished = true
        let view = temporarilyRevealedView
        temporarilyRevealedView = nil
        stopDisplayLink()
        playTarget?.removeFromSuperview()
        UIView.performWithoutAnimation {
            restoreTranslation()
            if restoreHidden { view?.isHidden = true }
            if let bar, view != nil { _ = prepareGlass(for: bar) }
        }
        removeBackdrop(fade: handedOff)
        if view != nil {
            writeDebugLog("[MiniPlayerStartup] \(handedOff ? "original_bar_handoff" : "early_bar_ended")")
        }
    }
}

private final class MiniPlayerStartupBackdrop: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    private let cutoutMask = CAShapeLayer()
    private var previousCutout = CGRect.null

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let gradient = layer as! CAGradientLayer
        gradient.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.72).cgColor,
                           UIColor.black.withAlphaComponent(0.88).cgColor]
        gradient.locations = [0, 0.55, 1]
        cutoutMask.fillRule = .evenOdd
        gradient.mask = cutoutMask
    }

    required init?(coder: NSCoder) { return nil }

    func update(frame: CGRect, cutout: CGRect) {
        guard self.frame != frame || previousCutout != cutout else { return }
        self.frame = frame
        previousCutout = cutout
        let outline = UIBezierPath(rect: bounds)
        outline.append(UIBezierPath(roundedRect: cutout, cornerRadius: cutout.height / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cutoutMask.frame = bounds
        cutoutMask.path = outline.cgPath
        CATransaction.commit()
    }
}

private final class MiniPlayerStartupTicker: NSObject {
    @objc func tick() { MiniPlayerStartupResume.sampleBar() }
}

struct MiniPlayerStartupResumeGroup: HookGroup {}

class MiniPlayerStartupBarHook: ClassHook<UIViewController> {
    typealias Group = MiniPlayerStartupResumeGroup
    static let targetName = "_TtC18NowPlaying_BarImpl27NowPlayingBarViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let view = target.viewIfLoaded, view.window != nil, !view.bounds.isEmpty else { return }
        MiniPlayerStartupResume.observeBar(target, view: view)
    }

    func viewDidAppear(_ animated: Bool) {
        orig.viewDidAppear(animated)
        if let view = target.viewIfLoaded {
            MiniPlayerStartupResume.observeBar(target, view: view)
        }
    }
}
